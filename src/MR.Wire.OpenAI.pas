unit MR.Wire.OpenAI;

{ OpenAI 兼容协议 <-> 统一内部模型。
   同时用于：解析本地 agent 发来的请求、构造发往 OpenAI 兼容上游的请求、
   解析上游响应、构造返回给客户端的响应。 }

interface

uses
  System.SysUtils,
  System.DateUtils,
  System.JSON,
  System.Generics.Collections,
  MR.Types,
  MR.JsonUtil;

function ParseOpenAIChatRequest(const ABody: string; out AReq: TMRRequest;
  out AError: string): Boolean;
function BuildOpenAIChatRequest(const AReq: TMRRequest; const AUpstreamModel: string;
  AStream: Boolean): string;
function ParseOpenAIChatResponse(const ABody: string; out AResp: TMRResponse;
  out AError: string): Boolean;
function BuildOpenAIChatCompletion(const AResp: TMRResponse; const AClientModel: string): string;
function BuildOpenAIError(AStatus: Integer; const AMessage, ACode: string): string;
function OpenAIErrorTypeForStatus(AStatus: Integer): string;

implementation

function OpenAIErrorTypeForStatus(AStatus: Integer): string;
begin
  case AStatus of
    400, 422: Result := 'invalid_request_error';
    401: Result := 'authentication_error';
    403: Result := 'permission_error';
    404: Result := 'not_found_error';
    429: Result := 'rate_limit_error';
  else
    if AStatus >= 500 then
      Result := 'api_error'
    else
      Result := 'invalid_request_error';
  end;
end;

function BuildOpenAIError(AStatus: Integer; const AMessage, ACode: string): string;
var
  Root, Err: TJSONObject;
begin
  Root := TJSONObject.Create;
  try
    Err := TJSONObject.Create;
    Err.AddPair('message', AMessage);
    Err.AddPair('type', OpenAIErrorTypeForStatus(AStatus));
    Err.AddPair('param', TJSONNull.Create);
    if ACode <> '' then
      Err.AddPair('code', ACode);
    Root.AddPair('error', Err);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function JsonTextContent(const AValue: TJSONValue): string;
var
  Arr: TJSONArray;
  I: Integer;
  Item: TJSONValue;
  PartObj: TJSONObject;
  PartType: string;
begin
  Result := '';
  if AValue = nil then
    Exit;
  if AValue is TJSONString then
    Result := TJSONString(AValue).Value
  else if AValue is TJSONNull then
    Result := ''
  else if AValue is TJSONArray then
  begin
    // 少数兼容渠道会返回 [{type:"text",text:"..."}] 形式
    Arr := TJSONArray(AValue);
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.Items[I];
      if Item is TJSONString then
        Result := Result + TJSONString(Item).Value
      else if Item is TJSONObject then
      begin
        PartObj := TJSONObject(Item);
        PartType := MRJsonStr(PartObj, 'type');
        if (PartType = 'text') or (PartType = 'input_text') or (PartType = 'output_text') then
          Result := Result + MRJsonStr(PartObj, 'text');
      end;
    end;
  end
  else
    Result := AValue.Value;
end;

/// 把 content 字段（字符串或内容块数组）解析为统一内容块
procedure ParseOpenAIContent(const AValue: TJSONValue; var AMsg: TMRMessage; out AError: string);
var
  Parts: TJSONArray;
  I: Integer;
  PartObj, ImgObj: TJSONObject;
  PartType, Text, Url: string;
begin
  AError := '';
  if AValue = nil then
    Exit;

  if AValue is TJSONString then
  begin
    Text := TJSONString(AValue).Value;
    if Text <> '' then
      AMsg.AddText(Text);
    Exit;
  end;

  if AValue is TJSONArray then
  begin
    Parts := TJSONArray(AValue);
    for I := 0 to Parts.Count - 1 do
    begin
      if not (Parts.Items[I] is TJSONObject) then
        Continue;
      PartObj := TJSONObject(Parts.Items[I]);
      PartType := MRJsonStr(PartObj, 'type');
      if (PartType = 'text') or (PartType = 'input_text') then
      begin
        Text := MRJsonStr(PartObj, 'text');
        if Text <> '' then
          AMsg.AddText(Text);
      end
      else if (PartType = 'image_url') or (PartType = 'input_image') then
      begin
        ImgObj := MRJsonObj(PartObj, 'image_url');
        if ImgObj <> nil then
          Url := MRJsonStr(ImgObj, 'url')
        else
          Url := MRJsonStr(PartObj, 'image_url');
        if Url = '' then
          Url := MRJsonStr(PartObj, 'url');
        if Url <> '' then
        begin
          SetLength(AMsg.Content, Length(AMsg.Content) + 1);
          AMsg.Content[High(AMsg.Content)] := TMRContentPart.ImageOf(Url);
        end;
      end;
    end;
    Exit;
  end;

  // 兜底：数字/布尔等
  AMsg.AddText(AValue.Value);
end;

function ParseOpenAIChatRequest(const ABody: string; out AReq: TMRRequest;
  out AError: string): Boolean;
var
  Root: TJSONValue;
  O, MsgObj, ToolObj, FnObj: TJSONObject;
  Msgs, ToolCalls, ToolsArr: TJSONArray;
  Msg: TMRMessage;
  I, J: Integer;
  Role: string;
  Part: TMRContentPart;
  ToolDef: TMRToolDef;
begin
  AReq := Default(TMRRequest);
  AError := '';
  Result := False;

  Root := TJSONObject.ParseJSONValue(ABody);
  if not (Root is TJSONObject) then
  begin
    Root.Free;
    AError := '请求体不是合法的 JSON 对象';
    Exit;
  end;

  try
    O := TJSONObject(Root);
    AReq.RawModel := Trim(MRJsonStr(O, 'model'));
    if AReq.RawModel = '' then
    begin
      AError := '缺少 model 字段';
      Exit;
    end;

    AReq.Stream := MRJsonBool(O, 'stream', False);
    if O.GetValue('max_tokens') <> nil then
      AReq.MaxTokens := MRJsonInt(O, 'max_tokens', 0)
    else
      AReq.MaxTokens := MRJsonInt(O, 'max_completion_tokens', 0);

    if O.GetValue('temperature') <> nil then
    begin
      AReq.Temperature := MRJsonNum(O, 'temperature', 1);
      AReq.HasTemperature := True;
    end;
    if O.GetValue('top_p') <> nil then
    begin
      AReq.TopP := MRJsonNum(O, 'top_p', 1);
      AReq.HasTopP := True;
    end;

    AReq.Stop := MRJsonStrArray(O, 'stop');

    Msgs := MRJsonArr(O, 'messages');
    if Msgs = nil then
    begin
      AError := '缺少 messages 数组';
      Exit;
    end;

    for I := 0 to Msgs.Count - 1 do
    begin
      if not (Msgs.Items[I] is TJSONObject) then
        Continue;
      MsgObj := TJSONObject(Msgs.Items[I]);
      Role := MRJsonStr(MsgObj, 'role');
      Msg := TMRMessage.New(MROpenAIToRole(Role));

      ParseOpenAIContent(MsgObj.GetValue('content'), Msg, AError);
      if AError <> '' then
        Exit;

      if Msg.Role = mrTool then
      begin
        Part := Default(TMRContentPart);
        Part.Kind := ckToolResult;
        Part.ToolUseId := MRJsonStr(MsgObj, 'tool_call_id');
        Part.Text := Msg.PlainText;
        SetLength(Msg.Content, 1);
        Msg.Content[0] := Part;
      end;

      // assistant 的 tool_calls
      ToolCalls := MRJsonArr(MsgObj, 'tool_calls');
      if ToolCalls <> nil then
        for J := 0 to ToolCalls.Count - 1 do
        begin
          if not (ToolCalls.Items[J] is TJSONObject) then
            Continue;
          FnObj := MRJsonObj(TJSONObject(ToolCalls.Items[J]), 'function');
          if FnObj = nil then
            Continue;
          Part := Default(TMRContentPart);
          Part.Kind := ckToolUse;
          Part.ToolUseId := MRJsonStr(TJSONObject(ToolCalls.Items[J]), 'id');
          Part.ToolName := MRJsonStr(FnObj, 'name');
          Part.ToolInputJson := MRJsonStr(FnObj, 'arguments', '{}');
          SetLength(Msg.Content, Length(Msg.Content) + 1);
          Msg.Content[High(Msg.Content)] := Part;
        end;

      SetLength(AReq.Messages, Length(AReq.Messages) + 1);
      AReq.Messages[High(AReq.Messages)] := Msg;
    end;

    ToolsArr := MRJsonArr(O, 'tools');
    if ToolsArr <> nil then
      for I := 0 to ToolsArr.Count - 1 do
      begin
        if not (ToolsArr.Items[I] is TJSONObject) then
          Continue;
        ToolObj := MRJsonObj(TJSONObject(ToolsArr.Items[I]), 'function');
        if ToolObj = nil then
          Continue;
        ToolDef := Default(TMRToolDef);
        ToolDef.Name := MRJsonStr(ToolObj, 'name');
        ToolDef.Description := MRJsonStr(ToolObj, 'description');
        if ToolObj.GetValue('parameters') <> nil then
          ToolDef.InputSchemaJson := ToolObj.GetValue('parameters').ToJSON
        else
          ToolDef.InputSchemaJson := '{"type":"object","properties":{}}';
        SetLength(AReq.Tools, Length(AReq.Tools) + 1);
        AReq.Tools[High(AReq.Tools)] := ToolDef;
      end;

    Result := True;
  finally
    Root.Free;
  end;
end;

function TextOnlyContent(AMsg: TMRMessage; out AHasImage: Boolean): string;
var
  I: Integer;
begin
  Result := '';
  AHasImage := False;
  for I := 0 to High(AMsg.Content) do
    case AMsg.Content[I].Kind of
      ckText, ckToolResult:
        begin
          if Result <> '' then
            Result := Result + #10;
          Result := Result + AMsg.Content[I].Text;
        end;
      ckImageUrl: AHasImage := True;
    end;
end;

function BuildOpenAIChatRequest(const AReq: TMRRequest; const AUpstreamModel: string;
  AStream: Boolean): string;
var
  O, MsgObj, PartObj, ImgObj, FnObj, CallObj, ToolObj, SchemaObj: TJSONObject;
  Msgs, Parts, Calls, ToolsArr: TJSONArray;
  I, J: Integer;
  Text: string;
  HasImage: Boolean;
  StopArr: TJSONArray;
begin
  O := TJSONObject.Create;
  try
    O.AddPair('model', AUpstreamModel);

    Msgs := TJSONArray.Create;
    O.AddPair('messages', Msgs);

    for I := 0 to High(AReq.Messages) do
    begin
      MsgObj := TJSONObject.Create;
      Msgs.AddElement(MsgObj);
      MsgObj.AddPair('role', MRRoleToOpenAI(AReq.Messages[I].Role));

      if AReq.Messages[I].Role = mrTool then
      begin
        if Length(AReq.Messages[I].Content) > 0 then
          MsgObj.AddPair('tool_call_id', AReq.Messages[I].Content[0].ToolUseId);
        MsgObj.AddPair('content', TextOnlyContent(AReq.Messages[I], HasImage));
        Continue;
      end;

      Text := TextOnlyContent(AReq.Messages[I], HasImage);
      if not HasImage then
        MsgObj.AddPair('content', Text)
      else
      begin
        Parts := TJSONArray.Create;
        MsgObj.AddPair('content', Parts);
        if Text <> '' then
        begin
          PartObj := TJSONObject.Create;
          PartObj.AddPair('type', 'text');
          PartObj.AddPair('text', Text);
          Parts.AddElement(PartObj);
        end;
        for J := 0 to High(AReq.Messages[I].Content) do
          if AReq.Messages[I].Content[J].Kind = ckImageUrl then
          begin
            PartObj := TJSONObject.Create;
            PartObj.AddPair('type', 'image_url');
            ImgObj := TJSONObject.Create;
            ImgObj.AddPair('url', AReq.Messages[I].Content[J].ImageUrl);
            PartObj.AddPair('image_url', ImgObj);
            Parts.AddElement(PartObj);
          end;
      end;

      // assistant 的 tool_calls
      Calls := nil;
      for J := 0 to High(AReq.Messages[I].Content) do
        if AReq.Messages[I].Content[J].Kind = ckToolUse then
        begin
          if Calls = nil then
            Calls := TJSONArray.Create;
          CallObj := TJSONObject.Create;
          CallObj.AddPair('id', AReq.Messages[I].Content[J].ToolUseId);
          CallObj.AddPair('type', 'function');
          FnObj := TJSONObject.Create;
          FnObj.AddPair('name', AReq.Messages[I].Content[J].ToolName);
          FnObj.AddPair('arguments', AReq.Messages[I].Content[J].ToolInputJson);
          CallObj.AddPair('function', FnObj);
          Calls.AddElement(CallObj);
        end;
      if Calls <> nil then
        MsgObj.AddPair('tool_calls', Calls);
    end;

    if AReq.MaxTokens > 0 then
      O.AddPair('max_tokens', TJSONNumber.Create(AReq.MaxTokens));
    if AReq.HasTemperature then
      O.AddPair('temperature', TJSONNumber.Create(AReq.Temperature));
    if AReq.HasTopP then
      O.AddPair('top_p', TJSONNumber.Create(AReq.TopP));

    if Length(AReq.Stop) > 0 then
    begin
      if Length(AReq.Stop) = 1 then
        O.AddPair('stop', AReq.Stop[0])
      else
      begin
        StopArr := TJSONArray.Create;
        for I := 0 to High(AReq.Stop) do
          StopArr.AddElement(TJSONString.Create(AReq.Stop[I]));
        O.AddPair('stop', StopArr);
      end;
    end;

    if Length(AReq.Tools) > 0 then
    begin
      ToolsArr := TJSONArray.Create;
      O.AddPair('tools', ToolsArr);
      for I := 0 to High(AReq.Tools) do
      begin
        ToolObj := TJSONObject.Create;
        ToolObj.AddPair('type', 'function');
        FnObj := TJSONObject.Create;
        FnObj.AddPair('name', AReq.Tools[I].Name);
        FnObj.AddPair('description', AReq.Tools[I].Description);
        SchemaObj := MRJsonParseObject(AReq.Tools[I].InputSchemaJson);
        if SchemaObj <> nil then
          FnObj.AddPair('parameters', SchemaObj)
        else
          FnObj.AddPair('parameters', TJSONObject.Create);
        ToolObj.AddPair('function', FnObj);
        ToolsArr.AddElement(ToolObj);
      end;
    end;

    if AStream then
      O.AddPair('stream', TJSONBool.Create(True));

    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function ParseOpenAIChatResponse(const ABody: string; out AResp: TMRResponse;
  out AError: string): Boolean;
var
  Root: TJSONValue;
  O, Choice, MsgObj, FnObj, Usage: TJSONObject;
  Choices, Calls: TJSONArray;
  I: Integer;
  Call: TMRToolCall;
  S: string;
begin
  AResp := Default(TMRResponse);
  AError := '';
  Result := False;

  Root := TJSONObject.ParseJSONValue(ABody);
  if not (Root is TJSONObject) then
  begin
    Root.Free;
    AError := '上游响应不是 JSON 对象';
    Exit;
  end;

  try
    O := TJSONObject(Root);
    AResp.Id := MRJsonStr(O, 'id');
    AResp.Model := MRJsonStr(O, 'model');

    Choices := MRJsonArr(O, 'choices');
    if (Choices = nil) or (Choices.Count = 0) or (not (Choices.Items[0] is TJSONObject)) then
    begin
      AError := '上游响应缺少 choices';
      Exit;
    end;

    Choice := TJSONObject(Choices.Items[0]);
    MsgObj := MRJsonObj(Choice, 'message');
    if MsgObj <> nil then
    begin
      AResp.Text := JsonTextContent(MsgObj.GetValue('content'));
      Calls := MRJsonArr(MsgObj, 'tool_calls');
      if Calls <> nil then
        for I := 0 to Calls.Count - 1 do
        begin
          if not (Calls.Items[I] is TJSONObject) then
            Continue;
          FnObj := MRJsonObj(TJSONObject(Calls.Items[I]), 'function');
          if FnObj = nil then
            Continue;
          Call := Default(TMRToolCall);
          Call.Id := MRJsonStr(TJSONObject(Calls.Items[I]), 'id');
          Call.Name := MRJsonStr(FnObj, 'name');
          Call.ArgumentsJson := MRJsonStr(FnObj, 'arguments', '{}');
          SetLength(AResp.ToolCalls, Length(AResp.ToolCalls) + 1);
          AResp.ToolCalls[High(AResp.ToolCalls)] := Call;
        end;
    end;

    S := MRJsonStr(Choice, 'finish_reason');
    if (S = 'length') then
      AResp.FinishReason := frLength
    else if (S = 'tool_calls') or (S = 'function_call') then
      AResp.FinishReason := frToolUse
    else if S = 'content_filter' then
      AResp.FinishReason := frContentFilter
    else
      AResp.FinishReason := frStop;

    Usage := MRJsonObj(O, 'usage');
    if Usage <> nil then
    begin
      if Usage.GetValue('prompt_tokens') <> nil then
        AResp.Usage.InputTokens := MRJsonInt(Usage, 'prompt_tokens', 0)
      else
        AResp.Usage.InputTokens := MRJsonInt(Usage, 'input_tokens', 0);
      if Usage.GetValue('completion_tokens') <> nil then
        AResp.Usage.OutputTokens := MRJsonInt(Usage, 'completion_tokens', 0)
      else
        AResp.Usage.OutputTokens := MRJsonInt(Usage, 'output_tokens', 0);
    end;

    Result := True;
  finally
    Root.Free;
  end;
end;

function BuildOpenAIChatCompletion(const AResp: TMRResponse; const AClientModel: string): string;
var
  Root, Choice, MsgObj, FnObj, CallObj, UsageObj: TJSONObject;
  Choices, Calls: TJSONArray;
  I: Integer;
begin
  Root := TJSONObject.Create;
  try
    if AResp.Id <> '' then
      Root.AddPair('id', AResp.Id)
    else
      Root.AddPair('id', 'chatcmpl-' + IntToStr(DateTimeToUnix(Now)));
    Root.AddPair('object', 'chat.completion');
    Root.AddPair('created', TJSONNumber.Create(DateTimeToUnix(Now)));
    Root.AddPair('model', AClientModel);

    Choices := TJSONArray.Create;
    Root.AddPair('choices', Choices);

    Choice := TJSONObject.Create;
    Choices.AddElement(Choice);
    Choice.AddPair('index', TJSONNumber.Create(0));

    MsgObj := TJSONObject.Create;
    Choice.AddPair('message', MsgObj);
    MsgObj.AddPair('role', 'assistant');

    if Length(AResp.ToolCalls) > 0 then
    begin
      if AResp.Text <> '' then
        MsgObj.AddPair('content', AResp.Text)
      else
        MsgObj.AddPair('content', TJSONNull.Create);
      Calls := TJSONArray.Create;
      MsgObj.AddPair('tool_calls', Calls);
      for I := 0 to High(AResp.ToolCalls) do
      begin
        CallObj := TJSONObject.Create;
        CallObj.AddPair('id', AResp.ToolCalls[I].Id);
        CallObj.AddPair('type', 'function');
        FnObj := TJSONObject.Create;
        FnObj.AddPair('name', AResp.ToolCalls[I].Name);
        FnObj.AddPair('arguments', AResp.ToolCalls[I].ArgumentsJson);
        CallObj.AddPair('function', FnObj);
        Calls.AddElement(CallObj);
      end;
    end
    else
      MsgObj.AddPair('content', AResp.Text);

    Choice.AddPair('finish_reason', MRFinishToOpenAI(AResp.FinishReason));

    UsageObj := TJSONObject.Create;
    UsageObj.AddPair('prompt_tokens', TJSONNumber.Create(AResp.Usage.InputTokens));
    UsageObj.AddPair('completion_tokens', TJSONNumber.Create(AResp.Usage.OutputTokens));
    UsageObj.AddPair('total_tokens', TJSONNumber.Create(AResp.Usage.Total));
    Root.AddPair('usage', UsageObj);

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

end.
