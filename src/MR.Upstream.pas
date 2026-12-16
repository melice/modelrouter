unit MR.Upstream;

{ 上游 HTTP 调用（Delphi RTL 的 THTTPClient，Windows 走系统 TLS，无需 OpenSSL DLL）。
   - PostJson：普通请求/响应
   - PostStream：把上游 SSE 按行推给回调，实现边收边转发 }

interface

uses
  System.SysUtils,
  System.Classes,
  System.Generics.Collections,
  System.Net.HttpClient,
  System.Net.URLClient,
  MR.Config,
  MR.Types,
  MR.Sse;

type
  TMRHttpResult = record
    Completed: Boolean;   // 是否完成了 HTTP 交换（拿到状态码）
    StatusCode: Integer;  // 0 = 网络层失败
    Body: string;
    ErrorMessage: string;
  end;

  TMRUpstreamClient = class
  public
    class function PostJson(APlan: TMRPlan; const APath, ABody: string;
      ATimeoutMs: Integer): TMRHttpResult;
    /// 返回值表示是否完成 HTTP 交换；ANetworkError 非空表示连接/超时失败；
    /// AClientAborted=True 表示回调要求停止（客户端已断开），此时不应惩罚 plan
    class function PostStream(APlan: TMRPlan; const APath, ABody: string;
      ATimeoutMs: Integer; const AOnChunk: TMRChunkProc;
      out AStatusCode: Integer; out ANetworkError: string;
      out AClientAborted: Boolean): Boolean;
  end;

implementation

type
  /// 回调返回 False 时用于中止 THTTPClient 读取的内部异常
  EMRStreamAborted = class(Exception);

  /// 逐行切分 SSE 的 TStream 接收器：THTTPClient 边读边 Write
  TMRStreamSink = class(TStream)
  private
    FSink: TMRChunkProc;
    FPending: TBytes;
    FPosition: Int64;
    FAborted: Boolean;
    procedure Drain;
  public
    constructor Create(const ASink: TMRChunkProc);
    /// 把最后一段没有换行结尾的数据也交出去（上游错误体常见）
    procedure Flush;
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    procedure SetSize(const NewSize: Int64); override;
    property Aborted: Boolean read FAborted;
  end;

constructor TMRStreamSink.Create(const ASink: TMRChunkProc);
begin
  inherited Create;
  FSink := ASink;
  FPosition := 0;
  FAborted := False;
end;

function TMRStreamSink.Read(var Buffer; Count: Longint): Longint;
begin
  Result := 0;
end;

function TMRStreamSink.Write(const Buffer; Count: Longint): Longint;
var
  Old: Integer;
begin
  if Count <= 0 then
    Exit(0);
  Old := Length(FPending);
  SetLength(FPending, Old + Count);
  Move(Buffer, FPending[Old], Count);
  Inc(FPosition, Count);
  Drain;
  Result := Count;
end;

function TMRStreamSink.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  if Origin = soBeginning then
    FPosition := Offset
  else if Origin = soCurrent then
    Inc(FPosition, Offset);
  // soEnd：只写不读，不支持从末尾定位
  Result := FPosition;
end;

procedure TMRStreamSink.SetSize(const NewSize: Int64);
begin
  // 只写不读，忽略
end;

procedure TMRStreamSink.Drain;
var
  I, Start: Integer;
  Line: string;
begin
  Start := 0;
  I := 0;
  while I <= High(FPending) do
  begin
    if FPending[I] = 10 then // #10
    begin
      Line := TEncoding.UTF8.GetString(FPending, Start, I - Start + 1);
      if Assigned(FSink) then
        if not FSink(Line) then
        begin
          FAborted := True;
          raise EMRStreamAborted.Create('客户端已断开');
        end;
      Start := I + 1;
    end;
    Inc(I);
  end;
  if Start > 0 then
  begin
    if Start >= Length(FPending) then
      SetLength(FPending, 0)
    else
      FPending := Copy(FPending, Start, Length(FPending) - Start);
  end;
end;

procedure TMRStreamSink.Flush;
var
  Line: string;
begin
  if (Length(FPending) = 0) or (not Assigned(FSink)) then
    Exit;
  Line := TEncoding.UTF8.GetString(FPending);
  SetLength(FPending, 0);
  if (Line <> '') and (Line[Length(Line)] <> #10) then
    Line := Line + #10;
  if not FSink(Line) then
  begin
    FAborted := True;
    raise EMRStreamAborted.Create('客户端已断开');
  end;
end;

procedure AddOrReplaceHeader(AList: TList<TNameValuePair>;
  const AName, AValue: string);
var
  I: Integer;
  Item: TNameValuePair;
begin
  for I := AList.Count - 1 downto 0 do
    if SameText(AList[I].Name, AName) then
      AList.Delete(I);
  if AValue <> '' then
  begin
    Item.Name := AName;
    Item.Value := AValue;
    AList.Add(Item);
  end;
end;

function BuildHeaders(APlan: TMRPlan; const AAccept: string): TNetHeaders;
var
  List: TList<TNameValuePair>;
  Pair: TPair<string, string>;
  I: Integer;
begin
  List := TList<TNameValuePair>.Create;
  try
    if APlan.Wire = wfAnthropic then
    begin
      AddOrReplaceHeader(List, 'x-api-key', APlan.ApiKey);
      AddOrReplaceHeader(List, 'anthropic-version', '2023-06-01');
    end
    else if Trim(APlan.ApiKey) <> '' then
      AddOrReplaceHeader(List, 'Authorization', 'Bearer ' + APlan.ApiKey);

    AddOrReplaceHeader(List, 'Content-Type', 'application/json');
    AddOrReplaceHeader(List, 'Accept', AAccept);

    // 配置里的额外头最后写入，允许覆盖上面的默认值（例如自定义鉴权头）
    for Pair in APlan.ExtraHeaders do
      if Trim(Pair.Key) <> '' then
        AddOrReplaceHeader(List, Pair.Key, Pair.Value);

    SetLength(Result, List.Count);
    for I := 0 to List.Count - 1 do
      Result[I] := List[I];
  finally
    List.Free;
  end;
end;

{ TMRUpstreamClient }

/// 把响应流内容按 UTF-8 取出；THTTPClient 可能不重置 Position，这里自己复位
function StreamToUtf8Text(AStream: TStream): string;
var
  Bytes: TBytes;
  Size: Integer;
begin
  Result := '';
  if AStream = nil then
    Exit;
  Size := Integer(AStream.Size);
  if Size <= 0 then
    Exit;
  SetLength(Bytes, Size);
  AStream.Position := 0;
  AStream.ReadBuffer(Bytes[0], Size);
  Result := TEncoding.UTF8.GetString(Bytes);
end;

class function TMRUpstreamClient.PostJson(APlan: TMRPlan; const APath, ABody: string;
  ATimeoutMs: Integer): TMRHttpResult;
var
  Client: THTTPClient;
  Src: TStringStream;
  RespStream: TMemoryStream;
  Resp: IHTTPResponse;
begin
  Result.Completed := False;
  Result.StatusCode := 0;
  Result.Body := '';
  Result.ErrorMessage := '';

  Client := THTTPClient.Create;
  Src := TStringStream.Create(ABody, TEncoding.UTF8);
  // 显式给出响应流：否则 4xx/5xx 时 THTTPClient 可能直接抛异常而不回传状态码与响应体
  RespStream := TMemoryStream.Create;
  try
    Client.ConnectionTimeout := ATimeoutMs;
    Client.ResponseTimeout := ATimeoutMs;
    Client.UserAgent := 'modelrouter/0.2';
    Client.HandleRedirects := True;
    Src.Position := 0;
    try
      Resp := Client.Post(APlan.UpstreamUrl(APath), Src, RespStream,
        BuildHeaders(APlan, 'application/json'));
      Result.Completed := True;
      Result.StatusCode := Resp.StatusCode;
      Result.Body := StreamToUtf8Text(RespStream);
    except
      on E: Exception do
      begin
        Result.Completed := False;
        Result.StatusCode := 0;
        // 异常前可能已经收到部分响应体，一并带上便于排查
        Result.Body := StreamToUtf8Text(RespStream);
        Result.ErrorMessage := E.ClassName + ': ' + E.Message;
      end;
    end;
  finally
    Resp := nil;
    RespStream.Free;
    Src.Free;
    Client.Free;
  end;
end;

class function TMRUpstreamClient.PostStream(APlan: TMRPlan; const APath, ABody: string;
  ATimeoutMs: Integer; const AOnChunk: TMRChunkProc;
  out AStatusCode: Integer; out ANetworkError: string;
  out AClientAborted: Boolean): Boolean;
var
  Client: THTTPClient;
  Src: TStringStream;
  Sink: TMRStreamSink;
  Resp: IHTTPResponse;
begin
  Result := False;
  AStatusCode := 0;
  ANetworkError := '';
  AClientAborted := False;

  Client := THTTPClient.Create;
  Src := TStringStream.Create(ABody, TEncoding.UTF8);
  Sink := TMRStreamSink.Create(AOnChunk);
  try
    Client.ConnectionTimeout := ATimeoutMs;
    Client.ResponseTimeout := ATimeoutMs;
    Client.UserAgent := 'modelrouter/0.2';
    Client.HandleRedirects := True;
    Src.Position := 0;
    try
      Resp := Client.Post(APlan.UpstreamUrl(APath), Src, Sink,
        BuildHeaders(APlan, 'text/event-stream'));
      Result := True;
      AStatusCode := Resp.StatusCode;
      // 上游可能最后一行没有换行（尤其是 JSON 错误体），这里补一次
      if not Sink.Aborted then
        Sink.Flush;
    except
      on E: Exception do
      begin
        Result := False;
        AStatusCode := 0;
        if Sink.Aborted then
        begin
          AClientAborted := True;
          ANetworkError := '客户端已断开';
        end
        else
          ANetworkError := E.ClassName + ': ' + E.Message;
      end;
    end;
    if Sink.Aborted then
    begin
      AClientAborted := True;
      Result := False;
    end;
  finally
    Resp := nil;
    Client.Free;
    Src.Free;
    Sink.Free;
  end;
end;

end.
