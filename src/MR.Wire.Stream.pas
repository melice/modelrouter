unit MR.Wire.Stream;

{ 跨协议 SSE 翻译：OpenAI chat.completion.chunk <-> Anthropic messages 事件流。
   本单元只处理 SSE 事件本身，HTTP 状态码、失败转移与错误序列化仍由 MR.Router 负责。

   OpenAI -> Anthropic：
     delta.content              -> content_block_delta(text_delta)
     delta.tool_calls[]         -> 先缓存，流结束时按顺序输出 tool_use 块
     finish_reason              -> message_delta.stop_reason
   Anthropic -> OpenAI：
     content_block(text)        -> delta.content
     content_block(tool_use)    -> delta.tool_calls[]（arguments 分片）
     message_delta.stop_reason  -> finish_reason
     message_stop               -> data: [DONE]

   工具调用在 OpenAI -> Anthropic 方向缓存到流结束，是因为 OpenAI 允许多个
   tool_call 交错分片，而 Anthropic 的内容块必须顺序开闭；工具参数通常很短，
   这样换来实现简单和结构正确。 }

interface

uses
  System.SysUtils,
  System.DateUtils,
  System.JSON,
  System.Generics.Collections,
  MR.Types,
  MR.JsonUtil,
  MR.Sse;

type
  TMRStreamTranslator = class
  private
    FClientWire: TMRWireFormat;
    FUpstreamWire: TMRWireFormat;
    FClientModel: string;
    FEmit: TMRChunkProc;
    FReader: TMRSseReader;
    FEmitted: Boolean;
    FFinished: Boolean;

    // OpenAI -> Anthropic
    FAnthropicStarted: Boolean;
    FAnthropicMessageId: string;
    FTextBlockOpen: Boolean;
    FTextBlockIndex: Integer;
    FNextBlockIndex: Integer;
    FInputTokens: Integer;
    FOutputTokens: Integer;
    FOpenAIFinishReason: string;
    FToolCalls: TList<TMRToolCall>;
    FToolCallIndexes: TDictionary<Integer, Integer>;

    // Anthropic -> OpenAI
    FOpenAIStarted: Boolean;
    FOpenAIFinished: Boolean;
    FOpenAIMessageId: string;
    FAnthropicStopReason: string;
    FNextToolIndex: Integer;
    FToolBlockMap: TDictionary<Integer, Integer>;
    function HandleOpenAIEvent(const AData: string): Boolean;
    function HandleAnthropicEvent(const AEventName, AData: string): Boolean;
    function EmitEvent(const AEventName, AData: string): Boolean;
    function EmitData(const AData: string): Boolean;
    function StartAnthropicMessage: Boolean;
    function EnsureAnthropicTextBlock: Boolean;
    function EmitAnthropicText(const AText: string): Boolean;
    function EmitAnthropicError(const ATypeName, AMessage: string): Boolean;
    function FinishAnthropicStream: Boolean;
    function StartOpenAIStream: Boolean;
    function EmitOpenAIText(const AText: string): Boolean;
    function EmitOpenAIToolStart(AIndex: Integer; const AId, AName, AInitialArgs: string): Boolean;
    function EmitOpenAIToolArguments(AIndex: Integer; const AArguments: string): Boolean;
    function EmitOpenAIFinish: Boolean;
    function EmitOpenAIError(const ATypeName, AMessage: string): Boolean;
    function FinishOpenAIStream: Boolean;
  public
    constructor Create(AClientWire, AUpstreamWire: TMRWireFormat;
      const AClientModel: string; const AEmit: TMRChunkProc);
    destructor Destroy; override;
    /// 喂入上游原始行；返回 False 表示客户端已断开
    function FeedLine(const ALine: string): Boolean;
    /// 上游正常结束：把最后一个没有空行收尾的事件和终止事件补完
    function Finish: Boolean;
    property Emitted: Boolean read FEmitted;
    property InputTokens: Integer read FInputTokens;
    property OutputTokens: Integer read FOutputTokens;
  end;

implementation

function NewStreamId(const APrefix: string; ASeq: Integer): string;
begin
  Result := APrefix + FormatDateTime('yyyymmddhhnnsszzz', Now) + '_' + IntToStr(ASeq);
end;

/// OpenAI content / Anthropic text 都可能是字符串或内容块数组
function JsonTextOf(AValue: TJSONValue): string;
var
  Arr: TJSONArray;
  I: Integer;
  Item: TJSONObject;
  PartType: string;
begin
  Result := '';
  if AValue = nil then
    Exit;
  if AValue is TJSONNull then
    Exit;
  if AValue is TJSONString then
    Exit(TJSONString(AValue).Value);
  if not (AValue is TJSONArray) then
  begin
    Result := AValue.Value;
    Exit;
  end;

  Arr := TJSONArray(AValue);
  for I := 0 to Arr.Count - 1 do
  begin
    if Arr.Items[I] is TJSONString then
      Result := Result + TJSONString(Arr.Items[I]).Value
    else if Arr.Items[I] is TJSONObject then
    begin
      Item := TJSONObject(Arr.Items[I]);
      PartType := MRJsonStr(Item, 'type');
      if (PartType = 'text') or (PartType = 'input_text') or (PartType = 'output_text') then
        Result := Result + MRJsonStr(Item, 'text');
    end;
  end;
end;

procedure ReadOpenAIUsage(AUsage: TJSONObject; var AInput, AOutput: Integer);
begin
  if AUsage = nil then
    Exit;
  if AUsage.GetValue('prompt_tokens') <> nil then
    AInput := MRJsonInt(AUsage, 'prompt_tokens', AInput)
  else if AUsage.GetValue('input_tokens') <> nil then
    AInput := MRJsonInt(AUsage, 'input_tokens', AInput);
  if AUsage.GetValue('completion_tokens') <> nil then
    AOutput := MRJsonInt(AUsage, 'completion_tokens', AOutput)
  else if AUsage.GetValue('output_tokens') <> nil then
    AOutput := MRJsonInt(AUsage, 'output_tokens', AOutput);
end;

procedure ReadAnthropicUsage(AUsage: TJSONObject; var AInput, AOutput: Integer);
begin
  if AUsage = nil then
    Exit;
  if AUsage.GetValue('input_tokens') <> nil then
    AInput := MRJsonInt(AUsage, 'input_tokens', AInput);
  if AUsage.GetValue('output_tokens') <> nil then
    AOutput := MRJsonInt(AUsage, 'output_tokens', AOutput);
end;

function OpenAIStopToAnthropic(const AReason: string; AHasTools: Boolean): string;
begin
  if AReason = 'length' then
    Result := 'max_tokens'
  else if (AReason = 'tool_calls') or (AReason = 'function_call') then
    Result := 'tool_use'
  else if AHasTools and ((AReason = '') or (AReason = 'stop')) then
    Result := 'tool_use' // 部分兼容渠道有工具调用却给 stop
  else
    Result := 'end_turn'; // stop / content_filter / 未知都归为 end_turn
end;

function AnthropicStopToOpenAI(const AReason: string; AHasTools: Boolean): string;
begin
  if AReason = 'max_tokens' then
    Result := 'length'
  else if AReason = 'tool_use' then
    Result := 'tool_calls'
  else if AReason = 'refusal' then
    Result := 'content_filter'
  else if AHasTools and ((AReason = '') or (AReason = 'end_turn')) then
    Result := 'tool_calls'
  else
    Result := 'stop'; // end_turn / stop_sequence / 未知
end;

/// 新建一个最小 OpenAI chunk，ADelta 由调用方填充
function NewOpenAIChunk(const AId, AModel: string; out ADelta: TJSONObject): TJSONObject;
var
  Root, Choice: TJSONObject;
  Choices: TJSONArray;
begin
  Root := TJSONObject.Create;
  Root.AddPair('id', AId);
  Root.AddPair('object', 'chat.completion.chunk');
  Root.AddPair('created', TJSONNumber.Create(DateTimeToUnix(Now)));
  Root.AddPair('model', AModel);

  Choices := TJSONArray.Create;
  Root.AddPair('choices', Choices);
  Choice := TJSONObject.Create;
  Choices.AddElement(Choice);
  Choice.AddPair('index', TJSONNumber.Create(0));

  ADelta := TJSONObject.Create;
  Choice.AddPair('delta', ADelta);
  Choice.AddPair('finish_reason', TJSONNull.Create);

  Result := Root;
end;

procedure SetOpenAIFinishReason(AChunk: TJSONObject; const AReason: string);
var
  Choices: TJSONArray;
  Choice: TJSONObject;
  Pair: TJSONPair;
begin
  Choices := MRJsonArr(AChunk, 'choices');
  if (Choices = nil) or (Choices.Count = 0) or (not (Choices.Items[0] is TJSONObject)) then
    Exit;
  Choice := TJSONObject(Choices.Items[0]);
  Pair := Choice.RemovePair('finish_reason');
  if Pair <> nil then
    Pair.Free;
  Choice.AddPair('finish_reason', AReason);
end;

{ TMRStreamTranslator }

constructor TMRStreamTranslator.Create(AClientWire, AUpstreamWire: TMRWireFormat;
  const AClientModel: string; const AEmit: TMRChunkProc);
begin
  inherited Create;
  FClientWire := AClientWire;
  FUpstreamWire := AUpstreamWire;
  FClientModel := AClientModel;
  FEmit := AEmit;
  FEmitted := False;
  FFinished := False;

  FAnthropicStarted := False;
  FAnthropicMessageId := '';
  FTextBlockOpen := False;
  FTextBlockIndex := -1;
  FNextBlockIndex := 0;
  FInputTokens := 0;
  FOutputTokens := 0;
  FOpenAIFinishReason := '';
  FToolCalls := TList<TMRToolCall>.Create;
  FToolCallIndexes := TDictionary<Integer, Integer>.Create;

  FOpenAIStarted := False;
  FOpenAIFinished := False;
  FOpenAIMessageId := '';
  FAnthropicStopReason := '';
  FNextToolIndex := 0;
  FToolBlockMap := TDictionary<Integer, Integer>.Create;

  FReader := TMRSseReader.Create(
    function(const AEvent: TMRSseEvent): Boolean
    begin
      if FUpstreamWire = wfOpenAI then
        Result := HandleOpenAIEvent(AEvent.Data)
      else
        Result := HandleAnthropicEvent(AEvent.EventName, AEvent.Data);
    end);
end;

destructor TMRStreamTranslator.Destroy;
begin
  FReader.Free;
  FToolCalls.Free;
  FToolCallIndexes.Free;
  FToolBlockMap.Free;
  inherited Destroy;
end;

function TMRStreamTranslator.EmitEvent(const AEventName, AData: string): Boolean;
begin
  if not Assigned(FEmit) then
    Exit(True);
  Result := FEmit(MRSseFrame(AEventName, AData));
  if Result then
    FEmitted := True;
end;

function TMRStreamTranslator.EmitData(const AData: string): Boolean;
begin
  Result := EmitEvent('', AData);
end;

function TMRStreamTranslator.FeedLine(const ALine: string): Boolean;
begin
  if FFinished then
    Exit(True);
  Result := FReader.Feed(ALine);
end;

function TMRStreamTranslator.Finish: Boolean;
begin
  if FFinished then
    Exit(True);

  // 最后一行 SSE 可能没有空行收尾，先让解析器分发残留事件
  Result := FReader.Finish;
  if not Result then
  begin
    FFinished := True;
    Exit;
  end;
  if FFinished then
    Exit(True);

  FFinished := True;
  if FClientWire = wfAnthropic then
    Result := FinishAnthropicStream
  else
    Result := FinishOpenAIStream;
end;

{ OpenAI -> Anthropic }

function TMRStreamTranslator.StartAnthropicMessage: Boolean;
var
  Root, Msg, Usage: TJSONObject;
begin
  if FAnthropicStarted then
    Exit(True);

  FAnthropicStarted := True;
  if FAnthropicMessageId = '' then
    FAnthropicMessageId := NewStreamId('msg_', 0);

  Root := TJSONObject.Create;
  try
    Root.AddPair('type', 'message_start');
    Msg := TJSONObject.Create;
    Msg.AddPair('id', FAnthropicMessageId);
    Msg.AddPair('type', 'message');
    Msg.AddPair('role', 'assistant');
    Msg.AddPair('model', FClientModel);
    Msg.AddPair('content', TJSONArray.Create);
    Msg.AddPair('stop_reason', TJSONNull.Create);
    Msg.AddPair('stop_sequence', TJSONNull.Create);
    Usage := TJSONObject.Create;
    Usage.AddPair('input_tokens', TJSONNumber.Create(FInputTokens));
    Usage.AddPair('output_tokens', TJSONNumber.Create(0));
    Msg.AddPair('usage', Usage);
    Root.AddPair('message', Msg);
    Result := EmitEvent('message_start', Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EnsureAnthropicTextBlock: Boolean;
var
  Root, Block: TJSONObject;
begin
  if FTextBlockOpen then
    Exit(True);

  FTextBlockOpen := True;
  FTextBlockIndex := FNextBlockIndex;
  Inc(FNextBlockIndex);

  Root := TJSONObject.Create;
  try
    Block := TJSONObject.Create;
    Block.AddPair('type', 'text');
    Block.AddPair('text', '');
    Root.AddPair('type', 'content_block_start');
    Root.AddPair('index', TJSONNumber.Create(FTextBlockIndex));
    Root.AddPair('content_block', Block);
    Result := EmitEvent('content_block_start', Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitAnthropicText(const AText: string): Boolean;
var
  Root, Delta: TJSONObject;
begin
  if AText = '' then
    Exit(True);
  if not StartAnthropicMessage then
    Exit(False);
  if not EnsureAnthropicTextBlock then
    Exit(False);

  Root := TJSONObject.Create;
  try
    Delta := TJSONObject.Create;
    Delta.AddPair('type', 'text_delta');
    Delta.AddPair('text', AText);
    Root.AddPair('type', 'content_block_delta');
    Root.AddPair('index', TJSONNumber.Create(FTextBlockIndex));
    Root.AddPair('delta', Delta);
    Result := EmitEvent('content_block_delta', Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitAnthropicError(const ATypeName, AMessage: string): Boolean;
var
  Root, Err: TJSONObject;
begin
  Root := TJSONObject.Create;
  try
    Root.AddPair('type', 'error');
    Err := TJSONObject.Create;
    Err.AddPair('type', ATypeName);
    Err.AddPair('message', AMessage);
    Root.AddPair('error', Err);
    Result := EmitEvent('error', Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.FinishAnthropicStream: Boolean;
var
  I, BlockIndex: Integer;
  Rec: TMRToolCall;
  Root, Delta, Usage, Block, StopDelta: TJSONObject;
begin
  Result := True;
  // 上游 200 但没有任何有效事件：交给 Router 当作空流处理
  if not FAnthropicStarted then
    Exit;

  if FTextBlockOpen then
  begin
    FTextBlockOpen := False;
    Root := TJSONObject.Create;
    try
      Root.AddPair('type', 'content_block_stop');
      Root.AddPair('index', TJSONNumber.Create(FTextBlockIndex));
      if not EmitEvent('content_block_stop', Root.ToJSON) then
        Exit(False);
    finally
      Root.Free;
    end;
  end;

  for I := 0 to FToolCalls.Count - 1 do
  begin
    Rec := FToolCalls[I];
    if Rec.Id = '' then
      Rec.Id := NewStreamId('toolu_', I);
    if Rec.Name = '' then
      Continue;

    BlockIndex := FNextBlockIndex;
    Inc(FNextBlockIndex);

    Root := TJSONObject.Create;
    try
      Block := TJSONObject.Create;
      Block.AddPair('type', 'tool_use');
      Block.AddPair('id', Rec.Id);
      Block.AddPair('name', Rec.Name);
      Block.AddPair('input', TJSONObject.Create);
      Root.AddPair('type', 'content_block_start');
      Root.AddPair('index', TJSONNumber.Create(BlockIndex));
      Root.AddPair('content_block', Block);
      if not EmitEvent('content_block_start', Root.ToJSON) then
        Exit(False);
    finally
      Root.Free;
    end;

    Root := TJSONObject.Create;
    try
      Delta := TJSONObject.Create;
      Delta.AddPair('type', 'input_json_delta');
      if Rec.ArgumentsJson <> '' then
        Delta.AddPair('partial_json', Rec.ArgumentsJson)
      else
        Delta.AddPair('partial_json', '{}');
      Root.AddPair('type', 'content_block_delta');
      Root.AddPair('index', TJSONNumber.Create(BlockIndex));
      Root.AddPair('delta', Delta);
      if not EmitEvent('content_block_delta', Root.ToJSON) then
        Exit(False);
    finally
      Root.Free;
    end;

    Root := TJSONObject.Create;
    try
      Root.AddPair('type', 'content_block_stop');
      Root.AddPair('index', TJSONNumber.Create(BlockIndex));
      if not EmitEvent('content_block_stop', Root.ToJSON) then
        Exit(False);
    finally
      Root.Free;
    end;
  end;

  // Anthropic 客户端期望至少有一个内容块；空回复补一个空文本块
  if FNextBlockIndex = 0 then
  begin
    if not EnsureAnthropicTextBlock then
      Exit(False);
    FTextBlockOpen := False;
    Root := TJSONObject.Create;
    try
      Root.AddPair('type', 'content_block_stop');
      Root.AddPair('index', TJSONNumber.Create(FTextBlockIndex));
      if not EmitEvent('content_block_stop', Root.ToJSON) then
        Exit(False);
    finally
      Root.Free;
    end;
  end;

  Root := TJSONObject.Create;
  try
    Root.AddPair('type', 'message_delta');
    StopDelta := TJSONObject.Create;
    StopDelta.AddPair('stop_reason',
      OpenAIStopToAnthropic(FOpenAIFinishReason, FToolCalls.Count > 0));
    StopDelta.AddPair('stop_sequence', TJSONNull.Create);
    Root.AddPair('delta', StopDelta);
    Usage := TJSONObject.Create;
    Usage.AddPair('output_tokens', TJSONNumber.Create(FOutputTokens));
    Root.AddPair('usage', Usage);
    if not EmitEvent('message_delta', Root.ToJSON) then
      Exit(False);
  finally
    Root.Free;
  end;

  Root := TJSONObject.Create;
  try
    Root.AddPair('type', 'message_stop');
    Result := EmitEvent('message_stop', Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.HandleOpenAIEvent(const AData: string): Boolean;
var
  O, Choice, Delta, Usage, Err, CallObj, Fn: TJSONObject;
  Choices, Calls: TJSONArray;
  I, J, ToolCallIndex, Slot: Integer;
  ChoiceIndex: Integer;
  Text, FinishReason, S: string;
  Rec: TMRToolCall;
begin
  Result := True;
  if Trim(AData) = '' then
    Exit;

  if Trim(AData) = '[DONE]' then
  begin
    Result := FinishAnthropicStream;
    FFinished := True;
    Exit;
  end;

  O := MRJsonParseObject(AData);
  if O = nil then
    Exit; // 非 JSON，交给 Router 按错误体处理
  try
    Err := MRJsonObj(O, 'error');
    if Err <> nil then
    begin
      Result := EmitAnthropicError(MRJsonStr(Err, 'type', 'api_error'),
        MRJsonStr(Err, 'message', '上游流式响应返回错误'));
      FFinished := True;
      Exit;
    end;

    if FAnthropicMessageId = '' then
      FAnthropicMessageId := MRJsonStr(O, 'id');

    Usage := MRJsonObj(O, 'usage');
    ReadOpenAIUsage(Usage, FInputTokens, FOutputTokens);

    Choices := MRJsonArr(O, 'choices');
    if Choices = nil then
      Exit;

    for I := 0 to Choices.Count - 1 do
    begin
      if not (Choices.Items[I] is TJSONObject) then
        Continue;
      Choice := TJSONObject(Choices.Items[I]);
      // 内部模型只承载单条回复，忽略 n>1 的其它 choice
      ChoiceIndex := MRJsonInt(Choice, 'index', I);
      if ChoiceIndex <> 0 then
        Continue;

      Delta := MRJsonObj(Choice, 'delta');
      if Delta <> nil then
      begin
        if not FAnthropicStarted then
          if not StartAnthropicMessage then
            Exit(False);

        Text := JsonTextOf(Delta.GetValue('content'));
        if (Text <> '') and (not EmitAnthropicText(Text)) then
          Exit(False);

        Calls := MRJsonArr(Delta, 'tool_calls');
        if Calls <> nil then
          for J := 0 to Calls.Count - 1 do
          begin
            if not (Calls.Items[J] is TJSONObject) then
              Continue;
            CallObj := TJSONObject(Calls.Items[J]);
            ToolCallIndex := MRJsonInt(CallObj, 'index', 0);

            if not FToolCallIndexes.TryGetValue(ToolCallIndex, Slot) then
            begin
              Slot := FToolCalls.Count;
              FToolCallIndexes.Add(ToolCallIndex, Slot);
              FToolCalls.Add(Default(TMRToolCall));
            end;

            Rec := FToolCalls[Slot];
            S := MRJsonStr(CallObj, 'id');
            if S <> '' then
              Rec.Id := S;
            Fn := MRJsonObj(CallObj, 'function');
            if Fn <> nil then
            begin
              S := MRJsonStr(Fn, 'name');
              if S <> '' then
                Rec.Name := S;
              Rec.ArgumentsJson := Rec.ArgumentsJson + MRJsonStr(Fn, 'arguments');
            end;
            FToolCalls[Slot] := Rec;
          end;
      end;

      FinishReason := MRJsonStr(Choice, 'finish_reason');
      if FinishReason <> '' then
        FOpenAIFinishReason := FinishReason;
    end;
  finally
    O.Free;
  end;
end;

{ Anthropic -> OpenAI }

function TMRStreamTranslator.StartOpenAIStream: Boolean;
var
  Root, Delta: TJSONObject;
begin
  if FOpenAIStarted then
    Exit(True);

  FOpenAIStarted := True;
  if FOpenAIMessageId = '' then
    FOpenAIMessageId := NewStreamId('chatcmpl-', 0);

  Root := NewOpenAIChunk(FOpenAIMessageId, FClientModel, Delta);
  try
    Delta.AddPair('role', 'assistant');
    Delta.AddPair('content', '');
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitOpenAIText(const AText: string): Boolean;
var
  Root, Delta: TJSONObject;
begin
  if AText = '' then
    Exit(True);
  if not StartOpenAIStream then
    Exit(False);

  Root := NewOpenAIChunk(FOpenAIMessageId, FClientModel, Delta);
  try
    Delta.AddPair('content', AText);
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitOpenAIToolStart(AIndex: Integer;
  const AId, AName, AInitialArgs: string): Boolean;
var
  Root, Delta, CallObj, Fn: TJSONObject;
  Calls: TJSONArray;
begin
  if not StartOpenAIStream then
    Exit(False);

  Root := NewOpenAIChunk(FOpenAIMessageId, FClientModel, Delta);
  try
    Calls := TJSONArray.Create;
    Delta.AddPair('tool_calls', Calls);
    CallObj := TJSONObject.Create;
    Calls.AddElement(CallObj);
    CallObj.AddPair('index', TJSONNumber.Create(AIndex));
    if AId <> '' then
      CallObj.AddPair('id', AId);
    CallObj.AddPair('type', 'function');
    Fn := TJSONObject.Create;
    Fn.AddPair('name', AName);
    Fn.AddPair('arguments', AInitialArgs);
    CallObj.AddPair('function', Fn);
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitOpenAIToolArguments(AIndex: Integer;
  const AArguments: string): Boolean;
var
  Root, Delta, CallObj, Fn: TJSONObject;
  Calls: TJSONArray;
begin
  if AArguments = '' then
    Exit(True);
  if not StartOpenAIStream then
    Exit(False);

  Root := NewOpenAIChunk(FOpenAIMessageId, FClientModel, Delta);
  try
    Calls := TJSONArray.Create;
    Delta.AddPair('tool_calls', Calls);
    CallObj := TJSONObject.Create;
    Calls.AddElement(CallObj);
    CallObj.AddPair('index', TJSONNumber.Create(AIndex));
    Fn := TJSONObject.Create;
    Fn.AddPair('arguments', AArguments);
    CallObj.AddPair('function', Fn);
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitOpenAIFinish: Boolean;
var
  Root, Delta, Usage: TJSONObject;
begin
  if FOpenAIFinished then
    Exit(True);
  if not FOpenAIStarted then
    Exit(True);

  FOpenAIFinished := True;
  Root := NewOpenAIChunk(FOpenAIMessageId, FClientModel, Delta);
  try
    SetOpenAIFinishReason(Root,
      AnthropicStopToOpenAI(FAnthropicStopReason, FNextToolIndex > 0));
    Usage := TJSONObject.Create;
    Usage.AddPair('prompt_tokens', TJSONNumber.Create(FInputTokens));
    Usage.AddPair('completion_tokens', TJSONNumber.Create(FOutputTokens));
    Usage.AddPair('total_tokens', TJSONNumber.Create(FInputTokens + FOutputTokens));
    Root.AddPair('usage', Usage);
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.EmitOpenAIError(const ATypeName, AMessage: string): Boolean;
var
  Root, Err: TJSONObject;
begin
  Root := TJSONObject.Create;
  try
    Err := TJSONObject.Create;
    Err.AddPair('message', AMessage);
    Err.AddPair('type', ATypeName);
    Root.AddPair('error', Err);
    Result := EmitData(Root.ToJSON);
  finally
    Root.Free;
  end;
end;

function TMRStreamTranslator.HandleAnthropicEvent(const AEventName, AData: string): Boolean;
var
  O, Msg, Usage, Block, Delta, Err: TJSONObject;
  EventType, BlockType, Text, S: string;
  Index, ToolIndex, Dummy: Integer;
  InputVal: TJSONValue;
  InitialArgs: string;
begin
  Result := True;
  if Trim(AData) = '' then
    Exit;

  O := MRJsonParseObject(AData);
  if O = nil then
    Exit;
  try
    EventType := MRJsonStr(O, 'type', AEventName);
    if EventType = '' then
      EventType := AEventName;

    if EventType = 'message_start' then
    begin
      Msg := MRJsonObj(O, 'message');
      if Msg <> nil then
      begin
        S := MRJsonStr(Msg, 'id');
        if S <> '' then
          FOpenAIMessageId := S;
        Usage := MRJsonObj(Msg, 'usage');
        ReadAnthropicUsage(Usage, FInputTokens, FOutputTokens);
      end;
      Result := StartOpenAIStream;
    end
    else if EventType = 'content_block_start' then
    begin
      if not StartOpenAIStream then
        Exit(False);
      Index := MRJsonInt(O, 'index', 0);
      Block := MRJsonObj(O, 'content_block');
      if Block = nil then
        Exit;
      BlockType := MRJsonStr(Block, 'type');

      if BlockType = 'text' then
      begin
        if not FToolBlockMap.TryGetValue(Index, Dummy) then
        begin
          FToolBlockMap.Add(Index, -1);
          Text := MRJsonStr(Block, 'text');
          if Text <> '' then
            Result := EmitOpenAIText(Text);
        end;
      end
      else if BlockType = 'tool_use' then
      begin
        if FToolBlockMap.TryGetValue(Index, Dummy) then
          Exit;
        ToolIndex := FNextToolIndex;
        Inc(FNextToolIndex);
        FToolBlockMap.Add(Index, ToolIndex);

        InitialArgs := '';
        InputVal := Block.GetValue('input');
        if (InputVal is TJSONObject) and (TJSONObject(InputVal).Count > 0) then
          InitialArgs := InputVal.ToJSON;
        Result := EmitOpenAIToolStart(ToolIndex, MRJsonStr(Block, 'id'),
          MRJsonStr(Block, 'name'), InitialArgs);
      end
      else
      begin
        if not FToolBlockMap.TryGetValue(Index, Dummy) then
          FToolBlockMap.Add(Index, -2); // thinking / redacted_thinking 等忽略
      end;
    end
    else if EventType = 'content_block_delta' then
    begin
      Index := MRJsonInt(O, 'index', 0);
      Delta := MRJsonObj(O, 'delta');
      if Delta = nil then
        Exit;
      S := MRJsonStr(Delta, 'type');
      if S = 'text_delta' then
        Result := EmitOpenAIText(MRJsonStr(Delta, 'text'))
      else if S = 'input_json_delta' then
      begin
        if FToolBlockMap.TryGetValue(Index, ToolIndex) then
          if ToolIndex >= 0 then
            Result := EmitOpenAIToolArguments(ToolIndex, MRJsonStr(Delta, 'partial_json'));
      end;
      // thinking_delta / signature_delta 等没有 OpenAI 等价物，忽略
    end
    else if EventType = 'content_block_stop' then
      Result := True
    else if EventType = 'message_delta' then
    begin
      Delta := MRJsonObj(O, 'delta');
      if Delta <> nil then
      begin
        S := MRJsonStr(Delta, 'stop_reason');
        if S <> '' then
          FAnthropicStopReason := S;
      end;
      Usage := MRJsonObj(O, 'usage');
      ReadAnthropicUsage(Usage, FInputTokens, FOutputTokens);
    end
    else if EventType = 'message_stop' then
    begin
      FFinished := True;
      Result := EmitOpenAIFinish;
      if Result then
        Result := EmitData('[DONE]');
    end
    else if EventType = 'error' then
    begin
      Err := MRJsonObj(O, 'error');
      if Err <> nil then
        Result := EmitOpenAIError(MRJsonStr(Err, 'type', 'api_error'),
          MRJsonStr(Err, 'message', '上游流式响应返回错误'))
      else
        Result := EmitOpenAIError('api_error', MRJsonStr(O, 'message', '上游流式响应返回错误'));
      if Result then
        Result := EmitData('[DONE]');
      FFinished := True;
    end;
    // ping 等事件忽略
  finally
    O.Free;
  end;
end;

function TMRStreamTranslator.FinishOpenAIStream: Boolean;
begin
  Result := True;
  // 没有任何事件（或连 message_start 都没有）时交给 Router 按空流处理
  if not FOpenAIStarted then
    Exit;
  if not EmitOpenAIFinish then
    Exit(False);
  Result := EmitData('[DONE]');
end;

end.
