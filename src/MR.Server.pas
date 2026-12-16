unit MR.Server;

{ 本地 HTTP 入口（Indy TIdHTTPServer）。
   暴露 OpenAI 兼容与 Anthropic 兼容两组端点，鉴权后交给 MR.Router 处理。
   流式响应使用 chunked 编码手工写帧，详见 StartSse / WriteChunk。 }

interface

uses
  System.SysUtils,
  System.Classes,
  System.JSON,
  System.DateUtils,
  IdContext,
  IdCustomHTTPServer,
  IdHTTPServer,
  IdGlobal,
  MR.Types,
  MR.Config,
  MR.Routing,
  MR.Logger,
  MR.Router,
  MR.Wire.OpenAI,
  MR.Wire.Anthropic;

type
  TMRServer = class
  private
    FConfig: TMRConfig;
    FRegistry: TMRRegistry;
    FRouter: TMRRouter;
    FLogger: TMRLogger;
    FServer: TIdHTTPServer;
    procedure HandleRequest(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
      AResponseInfo: TIdHTTPResponseInfo);
    procedure HandleModels(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
      AResponseInfo: TIdHTTPResponseInfo);
    procedure HandleChat(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
      AResponseInfo: TIdHTTPResponseInfo; AWire: TMRWireFormat);
    function ReadBody(ARequestInfo: TIdHTTPRequestInfo): string;
    function HeaderValue(ARequestInfo: TIdHTTPRequestInfo; const AName: string): string;
    function Authorized(ARequestInfo: TIdHTTPRequestInfo): Boolean;
    procedure SendJson(AResponseInfo: TIdHTTPResponseInfo; AStatus: Integer;
      const AJson: string);
    procedure SendProtocolError(AResponseInfo: TIdHTTPResponseInfo; AWire: TMRWireFormat;
      AStatus: Integer; const AType, AMessage: string);
    procedure StartSse(AContext: TIdContext; AResponseInfo: TIdHTTPResponseInfo);
    procedure WriteChunk(AContext: TIdContext; const AData: string);
    procedure EndSse(AContext: TIdContext);
  public
    constructor Create(AConfig: TMRConfig; ARegistry: TMRRegistry;
      ARouter: TMRRouter; ALogger: TMRLogger);
    destructor Destroy; override;
    procedure Start;
    procedure Stop;
    procedure Run;
  end;

implementation

/// 根据入口路径选择错误响应协议：Anthropic 端点返回 Anthropic 错误结构
function WireForPath(const APath: string): TMRWireFormat;
begin
  if APath.StartsWith('/v1/messages') then
    Result := wfAnthropic
  else
    Result := wfOpenAI;
end;

constructor TMRServer.Create(AConfig: TMRConfig; ARegistry: TMRRegistry;
  ARouter: TMRRouter; ALogger: TMRLogger);
begin
  inherited Create;
  FConfig := AConfig;
  FRegistry := ARegistry;
  FRouter := ARouter;
  FLogger := ALogger;
end;

destructor TMRServer.Destroy;
begin
  Stop;
  inherited Destroy;
end;

procedure TMRServer.Start;
var
  Obj: TJSONObject;
begin
  FServer := TIdHTTPServer.Create(nil);
  FServer.DefaultPort := FConfig.Port;
  FServer.MaxConnections := FConfig.MaxThreads;
  FServer.Bindings.Clear;
  with FServer.Bindings.Add do
  begin
    IP := FConfig.Host;
    Port := FConfig.Port;
  end;
  // Indy 中 GET/POST/HEAD 都走 OnCommandGet，其它方法走 OnCommandOther
  FServer.OnCommandGet := HandleRequest;
  FServer.OnCommandOther := HandleRequest;
  FServer.Active := True;

  Obj := TJSONObject.Create;
  Obj.AddPair('listen', FConfig.Host + ':' + IntToStr(FConfig.Port));
  Obj.AddPair('plans', TJSONNumber.Create(FRegistry.PlanCount));
  FLogger.Info('server_started', Obj);

  WriteLn('modelrouter 已启动：http://', FConfig.Host, ':', FConfig.Port);
  WriteLn('  OpenAI    : POST /v1/chat/completions, GET /v1/models');
  WriteLn('  Anthropic : POST /v1/messages');
  if Trim(FConfig.ClientApiKey) = '' then
    WriteLn('  鉴权      : 未启用（仅建议监听 127.0.0.1）')
  else
    WriteLn('  鉴权      : 需要 Bearer / x-api-key');
end;

procedure TMRServer.Stop;
begin
  if FServer = nil then
    Exit;
  try
    if FServer.Active then
      FServer.Active := False;
  except
    // 关闭期间的异常忽略
  end;
  FreeAndNil(FServer);
end;

procedure TMRServer.Run;
begin
  Start;
  WriteLn('按 Enter 停止服务...');
  try
    ReadLn;
  except
    // 标准输入被重定向/关闭时（脚本或后台启动）ReadLn 会抛 I/O 错误，
    // 这时退化为依赖进程终止来结束服务
  end;
  Stop;
  FLogger.Info('server_stopped', nil);
end;

function TMRServer.HeaderValue(ARequestInfo: TIdHTTPRequestInfo; const AName: string): string;
begin
  Result := Trim(ARequestInfo.RawHeaders.Values[AName]);
end;

function TMRServer.Authorized(ARequestInfo: TIdHTTPRequestInfo): Boolean;
var
  Auth, Key: string;
begin
  if Trim(FConfig.ClientApiKey) = '' then
    Exit(True);

  Auth := HeaderValue(ARequestInfo, 'Authorization');
  Key := '';
  if (Length(Auth) >= 7) and SameText(Copy(Auth, 1, 7), 'Bearer ') then
    Key := Trim(Copy(Auth, 8, MaxInt));
  if Key = '' then
    Key := HeaderValue(ARequestInfo, 'x-api-key');

  Result := Key = Trim(FConfig.ClientApiKey);
end;

function TMRServer.ReadBody(ARequestInfo: TIdHTTPRequestInfo): string;
var
  Bytes: TBytes;
  Size: Integer;
begin
  Result := '';
  if ARequestInfo.PostStream = nil then
    Exit;
  Size := Integer(ARequestInfo.PostStream.Size);
  if Size <= 0 then
    Exit;
  ARequestInfo.PostStream.Position := 0;
  SetLength(Bytes, Size);
  ARequestInfo.PostStream.ReadBuffer(Bytes[0], Size);
  Result := TEncoding.UTF8.GetString(Bytes);
  // 少数客户端会带 UTF-8 BOM，System.JSON 不认
  if (Length(Result) > 0) and (Result[1] = #$FEFF) then
    Delete(Result, 1, 1);
end;

procedure TMRServer.SendJson(AResponseInfo: TIdHTTPResponseInfo; AStatus: Integer;
  const AJson: string);
begin
  if AResponseInfo.HeaderHasBeenWritten then
    Exit;
  AResponseInfo.ResponseNo := AStatus;
  AResponseInfo.ContentType := 'application/json';
  AResponseInfo.CharSet := 'utf-8';
  AResponseInfo.ContentLength := Length(TEncoding.UTF8.GetBytes(AJson));
  AResponseInfo.ContentText := AJson;
end;

procedure TMRServer.SendProtocolError(AResponseInfo: TIdHTTPResponseInfo;
  AWire: TMRWireFormat; AStatus: Integer; const AType, AMessage: string);
begin
  if AWire = wfAnthropic then
    SendJson(AResponseInfo, AStatus, BuildAnthropicError(AStatus, AMessage, AType))
  else
    SendJson(AResponseInfo, AStatus, BuildOpenAIError(AStatus, AMessage, AType));
end;

procedure TMRServer.StartSse(AContext: TIdContext; AResponseInfo: TIdHTTPResponseInfo);
begin
  AResponseInfo.ResponseNo := 200;
  AResponseInfo.ContentType := 'text/event-stream';
  AResponseInfo.CharSet := 'utf-8';
  AResponseInfo.CustomHeaders.Add('Cache-Control: no-cache');
  AResponseInfo.CustomHeaders.Add('X-Accel-Buffering: no');
  AResponseInfo.ContentLength := -1;
  AResponseInfo.TransferEncoding := 'chunked';
  AResponseInfo.WriteHeader;
end;

procedure TMRServer.WriteChunk(AContext: TIdContext; const AData: string);
var
  Size: Integer;
begin
  if AData = '' then
    Exit;
  Size := TEncoding.UTF8.GetByteCount(AData);
  if Size = 0 then
    Exit;
  AContext.Connection.IOHandler.Write(IntToHex(Size, 1) + #13#10);
  AContext.Connection.IOHandler.Write(AData, IndyTextEncoding_UTF8);
  AContext.Connection.IOHandler.Write(#13#10);
  AContext.Connection.IOHandler.WriteBufferFlush;
end;

procedure TMRServer.EndSse(AContext: TIdContext);
begin
  AContext.Connection.IOHandler.Write('0' + #13#10 + #13#10);
  AContext.Connection.IOHandler.WriteBufferFlush;
end;

procedure TMRServer.HandleModels(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
  AResponseInfo: TIdHTTPResponseInfo);
var
  Root, Item: TJSONObject;
  Data: TJSONArray;
  Names: TStringList;
  I, J: Integer;
  Plan: TMRPlan;
begin
  Names := TStringList.Create;
  try
    Names.CaseSensitive := False;
    Names.Sorted := True;
    Names.Duplicates := dupIgnore;
    for I := 0 to FConfig.Plans.Count - 1 do
    begin
      Plan := FConfig.Plans[I];
      if not Plan.Enabled then
        Continue;
      if Trim(Plan.DefaultModel) <> '' then
        Names.Add(Plan.DefaultModel);
      for J := 0 to High(Plan.Models) do
        Names.Add(Plan.Models[J]);
    end;

    Root := TJSONObject.Create;
    try
      Root.AddPair('object', 'list');
      Data := TJSONArray.Create;
      Root.AddPair('data', Data);
      for I := 0 to Names.Count - 1 do
      begin
        Item := TJSONObject.Create;
        Item.AddPair('id', Names[I]);
        Item.AddPair('object', 'model');
        Item.AddPair('created', TJSONNumber.Create(DateTimeToUnix(Now)));
        Item.AddPair('owned_by', 'modelrouter');
        Data.AddElement(Item);
      end;
      SendJson(AResponseInfo, 200, Root.ToJSON);
    finally
      Root.Free;
    end;
  finally
    Names.Free;
  end;
end;

procedure TMRServer.HandleChat(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
  AResponseInfo: TIdHTTPResponseInfo; AWire: TMRWireFormat);
var
  Body, ParseErr, ErrorType, ErrorMessage, PlanId: string;
  Req: TMRRequest;
  ParseOk: Boolean;
  RouteResult: TMRRouteResult;
  Status: Integer;
  SseStarted, ClientGone, RouteClientGone: Boolean;
  ResponseText: string;
  LogObj: TJSONObject;
  LocalContext: TIdContext;
  LocalResponse: TIdHTTPResponseInfo;
begin
  Body := ReadBody(ARequestInfo);
  if Trim(Body) = '' then
  begin
    SendProtocolError(AResponseInfo, AWire, 400, 'invalid_request_error', '请求体为空');
    Exit;
  end;

  if FLogger.LogBodies then
  begin
    LogObj := TJSONObject.Create;
    LogObj.AddPair('path', ARequestInfo.Document);
    LogObj.AddPair('body', Body);
    FLogger.Debug('request_body', LogObj);
  end;

  if AWire = wfAnthropic then
    ParseOk := ParseAnthropicMessagesRequest(Body, Req, ParseErr)
  else
    ParseOk := ParseOpenAIChatRequest(Body, Req, ParseErr);

  if not ParseOk then
  begin
    FLogger.Warn('bad_request', nil);
    SendProtocolError(AResponseInfo, AWire, 400, 'invalid_request_error', ParseErr);
    Exit;
  end;

  if not Req.Stream then
  begin
    RouteResult := FRouter.Execute(Req);
    if RouteResult.Ok then
    begin
      if AWire = wfAnthropic then
        ResponseText := BuildAnthropicMessageResponse(RouteResult.Response, Req.RawModel)
      else
        ResponseText := BuildOpenAIChatCompletion(RouteResult.Response, Req.RawModel);
      SendJson(AResponseInfo, 200, ResponseText);
    end
    else
      SendProtocolError(AResponseInfo, AWire, RouteResult.ErrorStatus,
        RouteResult.ErrorType, RouteResult.ErrorMessage);
    Exit;
  end;

  // 流式：延迟到第一块数据再写 SSE 响应头，这样失败时还能返回普通 JSON 错误
  SseStarted := False;
  ClientGone := False;
  RouteClientGone := False;
  LocalContext := AContext;
  LocalResponse := AResponseInfo;

  // 客户端在请求体读完后、开始流式前就已关闭：不必再打上游
  if not LocalContext.Connection.Connected then
    Exit;

  try
    if FRouter.ExecuteStream(Req, Body, AWire,
      function(const AText: string): Boolean
      begin
        if ClientGone then
        begin
          Result := False;
          Exit;
        end;

        // Indy 的 Connected 在客户端关闭时可能先于写失败变为 False
        if not LocalContext.Connection.Connected then
        begin
          ClientGone := True;
          Result := False;
          Exit;
        end;

        if not SseStarted then
        begin
          try
            StartSse(LocalContext, LocalResponse);
            SseStarted := True;
          except
            ClientGone := True;
            Result := False;
            Exit;
          end;
        end;

        try
          WriteChunk(LocalContext, AText);
          Result := True;
        except
          // 写失败通常意味着客户端已断开；通知路由层停止读取上游
          ClientGone := True;
          Result := False;
        end;
      end,
      Status, ErrorType, ErrorMessage, PlanId, RouteClientGone) then
    begin
      if RouteClientGone then
        ClientGone := True;
      if not ClientGone then
      try
        EndSse(LocalContext);
      except
        ClientGone := True;
      end;
      Exit;
    end;
    if RouteClientGone then
      ClientGone := True;
  except
    on E: Exception do
    begin
      LogObj := TJSONObject.Create;
      LogObj.AddPair('message', E.ClassName + ': ' + E.Message);
      FLogger.Error('stream_exception', LogObj);
      if ClientGone then
        Exit;
      if SseStarted then
      begin
        try
          EndSse(LocalContext);
        except
          // 客户端可能已断开
        end;
        Exit;
      end;
      raise;
    end;
  end;

  if ClientGone then
    Exit;

  if SseStarted then
  begin
    // 已经发出部分事件，只能结束流
    try
      EndSse(LocalContext);
    except
      // 客户端可能已断开
    end;
    Exit;
  end;

  if Status < 100 then
    Status := 502;
  SendProtocolError(AResponseInfo, AWire, Status, ErrorType, ErrorMessage);
end;

procedure TMRServer.HandleRequest(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
  AResponseInfo: TIdHTTPResponseInfo);
var
  Path: string;
  P: Integer;
  Body: TJSONObject;
  Wire: TMRWireFormat;
begin
  Wire := wfOpenAI;
  try
    Path := ARequestInfo.Document;
    P := Pos('?', Path);
    if P > 0 then
      Path := Copy(Path, 1, P - 1);
    if Path = '' then
      Path := '/';
    Path := LowerCase(Path);
    while (Length(Path) > 1) and (Path[Length(Path)] = '/') do
      Delete(Path, Length(Path), 1);
    Wire := WireForPath(Path);

    // 本机工具：简单放行 CORS 预检
    if SameText(ARequestInfo.Command, 'OPTIONS') then
    begin
      AResponseInfo.ResponseNo := 204;
      AResponseInfo.CustomHeaders.Add('Access-Control-Allow-Origin: *');
      AResponseInfo.CustomHeaders.Add('Access-Control-Allow-Headers: *');
      AResponseInfo.CustomHeaders.Add('Access-Control-Allow-Methods: GET, POST, OPTIONS');
      Exit;
    end;

    if Path = '/health' then
    begin
      Body := TJSONObject.Create;
      try
        Body.AddPair('status', 'ok');
        Body.AddPair('plans', TJSONNumber.Create(FRegistry.PlanCount));
        SendJson(AResponseInfo, 200, Body.ToJSON);
      finally
        Body.Free;
      end;
      Exit;
    end;

    if not Authorized(ARequestInfo) then
    begin
      FLogger.Warn('auth_failed', nil);
      SendProtocolError(AResponseInfo, Wire, 401, 'authentication_error',
        '本地访问密钥无效');
      Exit;
    end;

    if Path = '/v1/models' then
      HandleModels(AContext, ARequestInfo, AResponseInfo)
    else if Path = '/v1/chat/completions' then
      HandleChat(AContext, ARequestInfo, AResponseInfo, wfOpenAI)
    else if Path = '/v1/messages' then
      HandleChat(AContext, ARequestInfo, AResponseInfo, wfAnthropic)
    else if Path = '/v1/messages/count_tokens' then
      SendProtocolError(AResponseInfo, wfAnthropic, 501, 'not_implemented',
        'count_tokens 尚未实现')
    else
      SendProtocolError(AResponseInfo, Wire, 404, 'not_found_error',
        '未知端点：' + Path);
  except
    on E: Exception do
    begin
      Body := TJSONObject.Create;
      Body.AddPair('message', E.ClassName + ': ' + E.Message);
      FLogger.Error('unhandled_exception', Body);
      // 已经进入 SSE 响应时不能再写 JSON，交给流式分支收尾
      if not AResponseInfo.HeaderHasBeenWritten then
      try
        SendProtocolError(AResponseInfo, Wire, 500, 'api_error',
          '网关内部错误：' + E.Message);
      except
        // 连接可能已断开
      end;
    end;
  end;
end;

end.
