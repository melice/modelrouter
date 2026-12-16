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
  MR.Types;

type
  /// 收到一行原始 SSE 文本（含行尾换行符）
  TMRChunkProc = reference to procedure(const AText: string);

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
    /// 返回值表示是否完成 HTTP 交换；ANetworkError 非空表示连接/超时失败
    class function PostStream(APlan: TMRPlan; const APath, ABody: string;
      ATimeoutMs: Integer; const AOnChunk: TMRChunkProc;
      out AStatusCode: Integer; out ANetworkError: string): Boolean;
  end;

implementation

type
  /// 逐行切分 SSE 的 TStream 接收器：THTTPClient 边读边 Write
  TMRStreamSink = class(TStream)
  private
    FSink: TMRChunkProc;
    FPending: TBytes;
    FPosition: Int64;
    procedure Drain;
  public
    constructor Create(const ASink: TMRChunkProc);
    function Read(var Buffer; Count: Longint): Longint; override;
    function Write(const Buffer; Count: Longint): Longint; override;
    function Seek(const Offset: Int64; Origin: TSeekOrigin): Int64; override;
    procedure SetSize(const NewSize: Int64); override;
  end;

constructor TMRStreamSink.Create(const ASink: TMRChunkProc);
begin
  inherited Create;
  FSink := ASink;
  FPosition := 0;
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
  Drain;
  Result := Count;
end;

function TMRStreamSink.Seek(const Offset: Int64; Origin: TSeekOrigin): Int64;
begin
  case Origin of
    soBeginning: FPosition := Offset;
    soCurrent: Inc(FPosition, Offset);
    soEnd: FPosition := Offset; // 接收器不支持回读
  end;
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
        FSink(Line);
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

function BuildHeaders(APlan: TMRPlan; const AAccept: string): TNetHeaders;
var
  List: TList<TNameValuePair>;
  Pair: TPair<string, string>;
begin
  List := TList<TNameValuePair>.Create;
  try
    if APlan.Wire = wfAnthropic then
    begin
      List.Add(TNameValuePair.Create('x-api-key', APlan.ApiKey));
      List.Add(TNameValuePair.Create('anthropic-version', '2023-06-01'));
    end
    else
      List.Add(TNameValuePair.Create('Authorization', 'Bearer ' + APlan.ApiKey));

    List.Add(TNameValuePair.Create('Content-Type', 'application/json'));
    List.Add(TNameValuePair.Create('Accept', AAccept));
    for Pair in APlan.ExtraHeaders do
      List.Add(TNameValuePair.Create(Pair.Key, Pair.Value));
    Result := List.ToArray;
  finally
    List.Free;
  end;
end;

{ TMRUpstreamClient }

class function TMRUpstreamClient.PostJson(APlan: TMRPlan; const APath, ABody: string;
  ATimeoutMs: Integer): TMRHttpResult;
var
  Client: THTTPClient;
  Src: TStringStream;
  Resp: IHTTPResponse;
begin
  Result.Completed := False;
  Result.StatusCode := 0;
  Result.Body := '';
  Result.ErrorMessage := '';

  Client := THTTPClient.Create;
  Src := TStringStream.Create(ABody, TEncoding.UTF8);
  try
    Client.ConnectionTimeout := ATimeoutMs;
    Client.ResponseTimeout := ATimeoutMs;
    Client.UserAgent := 'modelrouter/0.1';
    Client.HandleRedirects := True;
    Src.Position := 0;
    try
      Resp := Client.Post(APlan.UpstreamUrl(APath), Src, nil,
        BuildHeaders(APlan, 'application/json'));
      Result.Completed := True;
      Result.StatusCode := Resp.StatusCode;
      Result.Body := Resp.ContentAsString(TEncoding.UTF8);
    except
      on E: Exception do
      begin
        Result.Completed := False;
        Result.StatusCode := 0;
        Result.ErrorMessage := E.ClassName + ': ' + E.Message;
      end;
    end;
  finally
    Src.Free;
    Client.Free;
  end;
end;

class function TMRUpstreamClient.PostStream(APlan: TMRPlan; const APath, ABody: string;
  ATimeoutMs: Integer; const AOnChunk: TMRChunkProc;
  out AStatusCode: Integer; out ANetworkError: string): Boolean;
var
  Client: THTTPClient;
  Src: TStringStream;
  Sink: TMRStreamSink;
  Resp: IHTTPResponse;
begin
  Result := False;
  AStatusCode := 0;
  ANetworkError := '';

  Client := THTTPClient.Create;
  Src := TStringStream.Create(ABody, TEncoding.UTF8);
  Sink := TMRStreamSink.Create(AOnChunk);
  try
    Client.ConnectionTimeout := ATimeoutMs;
    Client.ResponseTimeout := ATimeoutMs;
    Client.UserAgent := 'modelrouter/0.1';
    Client.HandleRedirects := True;
    Src.Position := 0;
    try
      Resp := Client.Post(APlan.UpstreamUrl(APath), Src, Sink,
        BuildHeaders(APlan, 'text/event-stream'));
      Result := True;
      AStatusCode := Resp.StatusCode;
    except
      on E: Exception do
      begin
        Result := False;
        AStatusCode := 0;
        ANetworkError := E.ClassName + ': ' + E.Message;
      end;
    end;
  finally
    Resp := nil;
    Client.Free;
    Src.Free;
    Sink.Free;
  end;
end;

end.
