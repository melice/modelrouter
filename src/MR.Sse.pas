unit MR.Sse;

{ SSE（text/event-stream）的最小解析与序列化。
   上游读取与跨协议翻译共用同一套行级解析：调用方喂入原始文本，
   解析器按空行切出完整事件，翻译层只面对 event/data 两个字段。 }

interface

uses
  System.SysUtils;

type
  /// 写出一段原始 SSE 文本；返回 False 表示客户端已断开，调用方应停止读取上游
  TMRChunkProc = reference to function(const AText: string): Boolean;

  TMRSseEvent = record
    EventName: string; // event: 字段；空表示默认 message
    Data: string;      // 多行 data: 以 #10 拼接
  end;

  TMRSseEventProc = reference to function(const AEvent: TMRSseEvent): Boolean;

  TMRSseReader = class
  private
    FBuffer: string;
    FData: string;
    FEventName: string;
    FHasData: Boolean;
    FOnEvent: TMRSseEventProc;
    function HandleLine(const ALine: string): Boolean;
    function Dispatch: Boolean;
  public
    constructor Create(const AOnEvent: TMRSseEventProc);
    /// 喂入任意长度的文本；内部按 LF 切行，兼容 CRLF
    function Feed(const AText: string): Boolean;
    /// 流结束时把最后一个没有空行收尾的事件也交出去
    function Finish: Boolean;
  end;

/// 生成一个完整 SSE 帧（event 为空时只写 data:）
function MRSseFrame(const AEventName, AData: string): string;

implementation

constructor TMRSseReader.Create(const AOnEvent: TMRSseEventProc);
begin
  inherited Create;
  FOnEvent := AOnEvent;
end;

function TMRSseReader.HandleLine(const ALine: string): Boolean;
var
  FieldName, FieldValue: string;
  P: Integer;
begin
  Result := True;

  // 空行表示一个事件结束
  if ALine = '' then
    Exit(Dispatch);

  // 以冒号开头的是注释/心跳（例如 ": ping"）
  if ALine[1] = ':' then
    Exit;

  P := Pos(':', ALine);
  if P = 0 then
  begin
    FieldName := ALine;
    FieldValue := '';
  end
  else
  begin
    FieldName := Copy(ALine, 1, P - 1);
    FieldValue := Copy(ALine, P + 1, MaxInt);
    if (FieldValue <> '') and (FieldValue[1] = ' ') then
      Delete(FieldValue, 1, 1);
  end;

  if FieldName = 'event' then
    FEventName := FieldValue
  else if FieldName = 'data' then
  begin
    if FHasData then
      FData := FData + #10 + FieldValue
    else
    begin
      FData := FieldValue;
      FHasData := True;
    end;
  end;
  // id / retry 与翻译无关，忽略
end;

function TMRSseReader.Dispatch: Boolean;
var
  Event: TMRSseEvent;
begin
  Result := True;
  if (not FHasData) and (FEventName = '') then
    Exit;

  Event.EventName := FEventName;
  Event.Data := FData;
  FEventName := '';
  FData := '';
  FHasData := False;

  if Assigned(FOnEvent) then
    Result := FOnEvent(Event);
end;

function TMRSseReader.Feed(const AText: string): Boolean;
var
  I, Start: Integer;
  Line: string;
begin
  Result := True;
  if AText = '' then
    Exit;

  FBuffer := FBuffer + AText;
  Start := 1;
  for I := 1 to Length(FBuffer) do
    if FBuffer[I] = #10 then
    begin
      Line := Copy(FBuffer, Start, I - Start);
      if (Line <> '') and (Line[Length(Line)] = #13) then
        Delete(Line, Length(Line), 1);
      if not HandleLine(Line) then
        Exit(False);
      Start := I + 1;
    end;

  if Start > 1 then
    FBuffer := Copy(FBuffer, Start, MaxInt);
end;

function TMRSseReader.Finish: Boolean;
var
  Line: string;
begin
  Result := True;
  if FBuffer <> '' then
  begin
    Line := FBuffer;
    FBuffer := '';
    if (Line <> '') and (Line[Length(Line)] = #13) then
      Delete(Line, Length(Line), 1);
    if not HandleLine(Line) then
      Exit(False);
  end;
  Result := Dispatch;
end;

function MRSseFrame(const AEventName, AData: string): string;
var
  Data: string;
begin
  Data := AData;
  // 多行 data 需要每行都带 data: 前缀
  if Pos(#10, Data) > 0 then
    Data := StringReplace(Data, #10, #10 + 'data: ', [rfReplaceAll]);

  if AEventName <> '' then
    Result := 'event: ' + AEventName + #10
  else
    Result := '';
  Result := Result + 'data: ' + Data + #10#10;
end;

end.
