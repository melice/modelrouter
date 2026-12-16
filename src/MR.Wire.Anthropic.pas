unit MR.Wire.Anthropic;

{ Anthropic Messages 协议 <-> 统一内部模型。
   注意两处结构性差异：
   1) system 在 Anthropic 是顶层字段，内部模型用 mrSystem 消息承载；
   2) tool_result 属于 user 角色的内容块，内部模型用 mrTool 消息承载。 }

interface

uses
  System.SysUtils,
  System.JSON,
  System.Generics.Collections,
  MR.Types,
  MR.JsonUtil;

function ParseAnthropicMessagesRequest(const ABody: string; out AReq: TMRRequest;
  out AError: string): Boolean;
function BuildAnthropicMessagesRequest(const AReq: TMRRequest;
  const AUpstreamModel: string; AStream: Boolean): string;
function ParseAnthropicMessagesResponse(const ABody: string; out AResp: TMRResponse;
  out AError: string): Boolean;
function BuildAnthropicMessageResponse(const AResp: TMRResponse;
  const AClientModel: string): string;
function BuildAnthropicError(AStatus: Integer; const AMessage, ACode: string): string;
function AnthropicErrorTypeForStatus(AStatus: Integer): string;

implementation

function AnthropicErrorTypeForStatus(AStatus: Integer): string;
begin
  case AStatus of
    400, 422: Result := 'invalid_request_error';
    401: Result := 'authentication_error';
    403: Result := 'permission_error';
    404: Result := 'not_found_error';
    413: Result := 'request_too_large';
    429: Result := 'rate_limit_error';
    529: Result := 'overloaded_error';
  else
    if AStatus >= 500 then
      Result := 'api_error'
    else
      Result := 'invalid_request_error';
  end;
end;

function BuildAnthropicError(AStatus: Integer; const AMessage, ACode: string): string;
var
  Root, Err: TJSONObject;
begin
  Root := TJSONObject.Create;
  try
    Root.AddPair('type', 'error');
    Err := TJSONObject.Create;
    Err.AddPair('type', AnthropicErrorTypeForStatus(AStatus));
    Err.AddPair('message', AMessage);
    if ACode <> '' then
      Err.AddPair('code', ACode);
    Root.AddPair('error', Err);
    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function MediaTypeOfDataUrl(const AUrl: string): string;
var
  S: string;
  P: Integer;
begin
  Result := 'image/png';
  if not AUrl.StartsWith('data:') then
    Exit;
  S := Copy(AUrl, 6, MaxInt);
  P := Pos(';', S);
  if P > 1 then
    Result := Copy(S, 1, P - 1);
end;

function Base64OfDataUrl(const AUrl: string): string;
var
  P: Integer;
begin
  Result := '';
  P := Pos(';base64,', AUrl);
  if P > 0 then
    Result := Copy(AUrl, P + 8, MaxInt);
end;

/// Anthropic 内容块 -> 内部内容块
procedure ParseAnthropicBlocks(AValue: TJSONValue; var AMsg: TMRMessage; out AError: string);
var
  Arr: TJSONArray;
  I: Integer;
  Block, SrcObj, InputObj: TJSONObject;
  BlockType, S: string;
  Text: string;
  Part: TMRContentPart;
  Sub: TMRMessage;
begin
  AError := '';
  if AValue = nil then
    Exit;

  if AValue is TJSONString then
  begin
    AMsg.AddText(TJSONString(AValue).Value);
    Exit;
  end;

  if not (AValue is TJSONArray) then
  begin
    AMsg.AddText(AValue.Value);
    Exit;
  end;

  Arr := TJSONArray(AValue);
  for I := 0 to Arr.Count - 1 do
  begin
    if not (Arr.Items[I] is TJSONObject) then
      Continue;
    Block := TJSONObject(Arr.Items[I]);
    BlockType := MRJsonStr(Block, 'type');

    if BlockType = 'text' then
      AMsg.AddText(MRJsonStr(Block, 'text'))
    else if BlockType = 'image' then
    begin
      SrcObj := MRJsonObj(Block, 'source');
      if SrcObj = nil then
        Continue;
      Part := Default(TMRContentPart);
      Part.Kind := ckImageUrl;
      if MRJsonStr(SrcObj, 'type') = 'base64' then
        Part.ImageUrl := 'data:' + MRJsonStr(SrcObj, 'media_type', 'image/png') +
          ';base64,' + MRJsonStr(SrcObj, 'data')
      else
        Part.ImageUrl := MRJsonStr(SrcObj, 'url');
      SetLength(AMsg.Content, Length(AMsg.Content) + 1);
      AMsg.Content[High(AMsg.Content)] := Part;
    end
    else if BlockType = 'tool_use' then
    begin
      Part := Default(TMRContentPart);
      Part.Kind := ckToolUse;
      Part.ToolUseId := MRJsonStr(Block, 'id');
      Part.ToolName := MRJsonStr(Block, 'name');
      InputObj := MRJsonObj(Block, 'input');
      if InputObj <> nil then
        Part.ToolInputJson := InputObj.ToJSON
      else
        Part.ToolInputJson := '{}';
      SetLength(AMsg.Content, Length(AMsg.Content) + 1);
      AMsg.Content[High(AMsg.Content)] := Part;
    end
    else if BlockType = 'tool_result' then
    begin
      Part := Default(TMRContentPart);
      Part.Kind := ckToolResult;
      Part.ToolUseId := MRJsonStr(Block, 'tool_use_id');
      if Block.GetValue('content') is TJSONString then
        Part.Text := MRJsonStr(Block, 'content')
      else
      begin
        // 内容块数组，仅取文本
        Sub := TMRMessage.New(mrUser);
        ParseAnthropicBlocks(Block.GetValue('content'), Sub, AError);
        if AError <> '' then
          Exit;
        Part.Text := Sub.PlainText;
      end;
      SetLength(AMsg.Content, Length(AMsg.Content) + 1);
      AMsg.Content[High(AMsg.Content)] := Part;
    end
    else if BlockType = 'thinking' then
      // 暂不保留思维链
    else
      S := MRJsonStr(Block, 'text');
  end;
end;

function ParseAnthropicMessagesRequest(const ABody: string; out AReq: TMRRequest;
  out AError: string): Boolean;
var
  Root: TJSONValue;
  O, MsgObj, ToolObj: TJSONObject;
  Msgs, ToolsArr, StopArr: TJSONArray;
  SysVal: TJSONValue;
  SysMsg: TMRMessage;
  Msg, ToolMsg: TMRMessage;
  ToolParts, RestParts: TArray<TMRContentPart>;
  I, J: Integer;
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
    AReq.MaxTokens := MRJsonInt(O, 'max_tokens', 4096);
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
    AReq.Stop := MRJsonStrArray(O, 'stop_sequences');

    // system：字符串或文本块数组
    SysVal := O.GetValue('system');
    if SysVal <> nil then
    begin
      SysMsg := TMRMessage.New(mrSystem);
      if SysVal is TJSONString then
        SysMsg.AddText(TJSONString(SysVal).Value)
      else
      begin
        ParseAnthropicBlocks(SysVal, SysMsg, AError);
        if AError <> '' then
          Exit;
      end;
      SetLength(AReq.Messages, 1);
      AReq.Messages[0] := SysMsg;
    end;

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
      if MRJsonStr(MsgObj, 'role') = 'assistant' then
        Msg := TMRMessage.New(mrAssistant)
      else
        Msg := TMRMessage.New(mrUser);
      ParseAnthropicBlocks(MsgObj.GetValue('content'), Msg, AError);
      if AError <> '' then
        Exit;

      // Anthropic 的 tool_result 挂在 user 消息里；内部模型统一拆成 mrTool 消息，
      // 这样转成 OpenAI 时可以直接映射为 role:"tool"。
      ToolParts := nil;
      RestParts := nil;
      for J := 0 to High(Msg.Content) do
        if Msg.Content[J].Kind = ckToolResult then
        begin
          SetLength(ToolParts, Length(ToolParts) + 1);
          ToolParts[High(ToolParts)] := Msg.Content[J];
        end
        else
        begin
          SetLength(RestParts, Length(RestParts) + 1);
          RestParts[High(RestParts)] := Msg.Content[J];
        end;

      for J := 0 to High(ToolParts) do
      begin
        ToolMsg := TMRMessage.New(mrTool);
        SetLength(ToolMsg.Content, 1);
        ToolMsg.Content[0] := ToolParts[J];
        SetLength(AReq.Messages, Length(AReq.Messages) + 1);
        AReq.Messages[High(AReq.Messages)] := ToolMsg;
      end;

      if Length(RestParts) > 0 then
      begin
        Msg.Content := RestParts;
        SetLength(AReq.Messages, Length(AReq.Messages) + 1);
        AReq.Messages[High(AReq.Messages)] := Msg;
      end;
    end;

    ToolsArr := MRJsonArr(O, 'tools');
    if ToolsArr <> nil then
      for I := 0 to ToolsArr.Count - 1 do
      begin
        if not (ToolsArr.Items[I] is TJSONObject) then
          Continue;
        ToolObj := TJSONObject(ToolsArr.Items[I]);
        ToolDef := Default(TMRToolDef);
        ToolDef.Name := MRJsonStr(ToolObj, 'name');
        ToolDef.Description := MRJsonStr(ToolObj, 'description');
        if ToolObj.GetValue('input_schema') <> nil then
          ToolDef.InputSchemaJson := ToolObj.GetValue('input_schema').ToJSON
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

function BuildAnthropicMessagesRequest(const AReq: TMRRequest;
  const AUpstreamModel: string; AStream: Boolean): string;
var
  O, MsgObj, BlockObj, SrcObj, ToolObj, InputObj: TJSONObject;
  Msgs, Target, ToolsArr, StopArr: TJSONArray;
  I, J: Integer;
  SystemText, RoleStr: string;
  LastMsg: TJSONObject;
  Part: TMRContentPart;
begin
  O := TJSONObject.Create;
  try
    O.AddPair('model', AUpstreamModel);
    if AReq.MaxTokens > 0 then
      O.AddPair('max_tokens', TJSONNumber.Create(AReq.MaxTokens))
    else
      O.AddPair('max_tokens', TJSONNumber.Create(4096));

    SystemText := '';
    for I := 0 to High(AReq.Messages) do
      if AReq.Messages[I].Role = mrSystem then
      begin
        if SystemText <> '' then
          SystemText := SystemText + #10#10;
        SystemText := SystemText + AReq.Messages[I].PlainText;
      end;
    if SystemText <> '' then
      O.AddPair('system', SystemText);

    Msgs := TJSONArray.Create;
    O.AddPair('messages', Msgs);
    LastMsg := nil;
    Target := nil;

    for I := 0 to High(AReq.Messages) do
    begin
      if AReq.Messages[I].Role = mrSystem then
        Continue;
      if AReq.Messages[I].Role = mrAssistant then
        RoleStr := 'assistant'
      else
        RoleStr := 'user';

      if (LastMsg <> nil) and (LastMsg.GetValue('role').Value = RoleStr) then
      begin
        // Anthropic 要求 user/assistant 交替，同角色相邻消息合并
      end
      else
      begin
        MsgObj := TJSONObject.Create;
        MsgObj.AddPair('role', RoleStr);
        Target := TJSONArray.Create;
        MsgObj.AddPair('content', Target);
        Msgs.AddElement(MsgObj);
        LastMsg := MsgObj;
      end;

      for J := 0 to High(AReq.Messages[I].Content) do
      begin
        Part := AReq.Messages[I].Content[J];
        case Part.Kind of
          ckText:
            begin
              if Part.Text = '' then
                Continue;
              BlockObj := TJSONObject.Create;
              BlockObj.AddPair('type', 'text');
              BlockObj.AddPair('text', Part.Text);
              Target.AddElement(BlockObj);
            end;
          ckImageUrl:
            begin
              BlockObj := TJSONObject.Create;
              BlockObj.AddPair('type', 'image');
              SrcObj := TJSONObject.Create;
              if Part.ImageUrl.StartsWith('data:') then
              begin
                SrcObj.AddPair('type', 'base64');
                SrcObj.AddPair('media_type', MediaTypeOfDataUrl(Part.ImageUrl));
                SrcObj.AddPair('data', Base64OfDataUrl(Part.ImageUrl));
              end
              else
              begin
                SrcObj.AddPair('type', 'url');
                SrcObj.AddPair('url', Part.ImageUrl);
              end;
              BlockObj.AddPair('source', SrcObj);
              Target.AddElement(BlockObj);
            end;
          ckToolUse:
            begin
              BlockObj := TJSONObject.Create;
              BlockObj.AddPair('type', 'tool_use');
              BlockObj.AddPair('id', Part.ToolUseId);
              BlockObj.AddPair('name', Part.ToolName);
              InputObj := MRJsonParseObject(Part.ToolInputJson);
              if InputObj <> nil then
                BlockObj.AddPair('input', InputObj)
              else
                BlockObj.AddPair('input', TJSONObject.Create);
              Target.AddElement(BlockObj);
            end;
          ckToolResult:
            begin
              BlockObj := TJSONObject.Create;
              BlockObj.AddPair('type', 'tool_result');
              BlockObj.AddPair('tool_use_id', Part.ToolUseId);
              BlockObj.AddPair('content', Part.Text);
              Target.AddElement(BlockObj);
            end;
        end;
      end;

      // 空内容兜底，避免上游 400
      if Target.Count = 0 then
      begin
        BlockObj := TJSONObject.Create;
        BlockObj.AddPair('type', 'text');
        BlockObj.AddPair('text', ' ');
        Target.AddElement(BlockObj);
      end;
    end;

    if Length(AReq.Tools) > 0 then
    begin
      ToolsArr := TJSONArray.Create;
      O.AddPair('tools', ToolsArr);
      for I := 0 to High(AReq.Tools) do
      begin
        ToolObj := TJSONObject.Create;
        ToolObj.AddPair('name', AReq.Tools[I].Name);
        ToolObj.AddPair('description', AReq.Tools[I].Description);
        InputObj := MRJsonParseObject(AReq.Tools[I].InputSchemaJson);
        if InputObj <> nil then
          ToolObj.AddPair('input_schema', InputObj)
        else
          ToolObj.AddPair('input_schema', TJSONObject.Create);
        ToolsArr.AddElement(ToolObj);
      end;
    end;

    if AReq.HasTemperature then
      O.AddPair('temperature', TJSONNumber.Create(AReq.Temperature));
    if AReq.HasTopP then
      O.AddPair('top_p', TJSONNumber.Create(AReq.TopP));

    if Length(AReq.Stop) > 0 then
    begin
      StopArr := TJSONArray.Create;
      for I := 0 to High(AReq.Stop) do
        StopArr.AddElement(TJSONString.Create(AReq.Stop[I]));
      O.AddPair('stop_sequences', StopArr);
    end;

    if AStream then
      O.AddPair('stream', TJSONBool.Create(True));

    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function ParseAnthropicMessagesResponse(const ABody: string; out AResp: TMRResponse;
  out AError: string): Boolean;
var
  Root: TJSONValue;
  O, Block, Usage: TJSONObject;
  Content: TJSONArray;
  I: Integer;
  BlockType, StopReason: string;
  Call: TMRToolCall;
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

    Content := MRJsonArr(O, 'content');
    if Content <> nil then
      for I := 0 to Content.Count - 1 do
      begin
        if not (Content.Items[I] is TJSONObject) then
          Continue;
        Block := TJSONObject(Content.Items[I]);
        BlockType := MRJsonStr(Block, 'type');
        if BlockType = 'text' then
        begin
          if AResp.Text <> '' then
            AResp.Text := AResp.Text + #10;
          AResp.Text := AResp.Text + MRJsonStr(Block, 'text');
        end
        else if BlockType = 'tool_use' then
        begin
          Call := Default(TMRToolCall);
          Call.Id := MRJsonStr(Block, 'id');
          Call.Name := MRJsonStr(Block, 'name');
          if Block.GetValue('input') <> nil then
            Call.ArgumentsJson := Block.GetValue('input').ToJSON
          else
            Call.ArgumentsJson := '{}';
          SetLength(AResp.ToolCalls, Length(AResp.ToolCalls) + 1);
          AResp.ToolCalls[High(AResp.ToolCalls)] := Call;
        end;
      end;

    StopReason := MRJsonStr(O, 'stop_reason');
    if StopReason = 'max_tokens' then
      AResp.FinishReason := frLength
    else if StopReason = 'tool_use' then
      AResp.FinishReason := frToolUse
    else
      AResp.FinishReason := frStop;

    Usage := MRJsonObj(O, 'usage');
    if Usage <> nil then
    begin
      AResp.Usage.InputTokens := MRJsonInt(Usage, 'input_tokens', 0);
      AResp.Usage.OutputTokens := MRJsonInt(Usage, 'output_tokens', 0);
    end;

    Result := True;
  finally
    Root.Free;
  end;
end;

function BuildAnthropicMessageResponse(const AResp: TMRResponse;
  const AClientModel: string): string;
var
  Root, Usage, Block, InputObj: TJSONObject;
  Content: TJSONArray;
  I: Integer;
begin
  Root := TJSONObject.Create;
  try
    if AResp.Id <> '' then
      Root.AddPair('id', AResp.Id)
    else
      Root.AddPair('id', 'msg_local');
    Root.AddPair('type', 'message');
    Root.AddPair('role', 'assistant');
    Root.AddPair('model', AClientModel);

    Content := TJSONArray.Create;
    Root.AddPair('content', Content);

    if AResp.Text <> '' then
    begin
      Block := TJSONObject.Create;
      Block.AddPair('type', 'text');
      Block.AddPair('text', AResp.Text);
      Content.AddElement(Block);
    end;

    for I := 0 to High(AResp.ToolCalls) do
    begin
      Block := TJSONObject.Create;
      Block.AddPair('type', 'tool_use');
      Block.AddPair('id', AResp.ToolCalls[I].Id);
      Block.AddPair('name', AResp.ToolCalls[I].Name);
      InputObj := MRJsonParseObject(AResp.ToolCalls[I].ArgumentsJson);
      if InputObj <> nil then
        Block.AddPair('input', InputObj)
      else
        Block.AddPair('input', TJSONObject.Create);
      Content.AddElement(Block);
    end;

    if Content.Count = 0 then
    begin
      Block := TJSONObject.Create;
      Block.AddPair('type', 'text');
      Block.AddPair('text', '');
      Content.AddElement(Block);
    end;

    Root.AddPair('stop_reason', MRFinishToAnthropic(AResp.FinishReason));
    Root.AddPair('stop_sequence', TJSONNull.Create);

    Usage := TJSONObject.Create;
    Usage.AddPair('input_tokens', TJSONNumber.Create(AResp.Usage.InputTokens));
    Usage.AddPair('output_tokens', TJSONNumber.Create(AResp.Usage.OutputTokens));
    Root.AddPair('usage', Usage);

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

end.
