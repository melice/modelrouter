unit MR.Router;

{ 路由编排：选 plan -> 调上游 -> 失败转移 -> 回填统计。
   非流式与流式都支持跨协议转换；流式时同协议原样透传，跨协议逐事件翻译。 }

interface

uses
  System.SysUtils,
  System.DateUtils,
  System.JSON,
  MR.Types,
  MR.Config,
  MR.Routing,
  MR.Logger,
  MR.Upstream,
  MR.JsonUtil,
  MR.Sse,
  MR.Wire.Stream,
  MR.Wire.OpenAI,
  MR.Wire.Anthropic;

type
  TMRRouteResult = record
    Ok: Boolean;
    Response: TMRResponse;
    ErrorStatus: Integer;
    ErrorType: string;
    ErrorMessage: string;
    PlanId: string;
    Attempts: Integer;
    LatencyMs: Int64;
  end;

  TMRRouter = class
  private
    FConfig: TMRConfig;
    FRegistry: TMRRegistry;
    FLogger: TMRLogger;
    function UpstreamModelFor(APlan: TMRPlan; const AReq: TMRRequest): string;
    class function BuildBody(APlan: TMRPlan; const AReq: TMRRequest;
      const AModel: string): string;
    class function ParseBody(APlan: TMRPlan; const ABody: string;
      out AResp: TMRResponse; out AError: string): Boolean;
    procedure LogRequestDone(const AModel: string; AOk: Boolean;
      AStatus, AAttempts: Integer; const APlanId: string; ALatencyMs: Int64;
      AInputTokens, AOutputTokens: Integer);
    procedure LogPlanSkipped(const APlanId, AReason: string);
    procedure LogClientGone(const APlanId, AModel: string; AEmitted: Boolean);
  public
    constructor Create(AConfig: TMRConfig; ARegistry: TMRRegistry; ALogger: TMRLogger);
    function Execute(const AReq: TMRRequest): TMRRouteResult;
    /// 流式执行：AOnChunk 写出客户端 SSE，返回 False 表示客户端已断开；
    /// 同协议原样转发，跨协议由 MR.Wire.Stream 逐事件翻译
    function ExecuteStream(const AReq: TMRRequest; const ARawBody: string;
      AWire: TMRWireFormat; const AOnChunk: TMRChunkProc;
      out AStatus: Integer; out AErrorType, AErrorMessage, APlanId: string;
      out AClientGone: Boolean): Boolean;
  end;

implementation

function ExtractErrorMessage(const ABody: string): string;
var
  O, Err: TJSONObject;
begin
  Result := Trim(ABody);
  if Result = '' then
    Result := '上游返回空响应';

  O := MRJsonParseObject(ABody);
  if O <> nil then
  try
    Err := MRJsonObj(O, 'error');
    if Err <> nil then
    begin
      Result := MRJsonStr(Err, 'message', Result);
      if Result = '' then
        Result := MRJsonStr(Err, 'type', '上游返回错误');
    end
    else
      Result := MRJsonStr(O, 'message', Result);
  finally
    O.Free;
  end;

  if Length(Result) > 500 then
    Result := Copy(Result, 1, 500) + '...';
end;

/// 把客户端原始请求里的 model 换成该 plan 实际需要的模型名
function PatchModelField(const ARawBody, AModel: string): string;
var
  O: TJSONObject;
  Pair: TJSONPair;
begin
  O := MRJsonParseObject(ARawBody);
  if O = nil then
    Exit(ARawBody);
  try
    Pair := O.RemovePair('model');
    Pair.Free;
    O.AddPair('model', AModel);
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

/// 上游错误码 -> 返回给客户端的错误码
function NormalizeClientStatus(AUpstreamStatus: Integer): Integer;
begin
  case AUpstreamStatus of
    401, 403, 404: Result := 502; // 属于“这个 plan 用不了”，不是客户端的错
    0: Result := 502;
    429: Result := 429;
  else
    if AUpstreamStatus >= 500 then
      Result := 502
    else
      Result := AUpstreamStatus;
  end;
end;

/// 判断一行是否属于 SSE 协议字段；非 SSE 行按错误体收集
function IsSseLine(const ALine: string): Boolean;
begin
  Result := ALine.StartsWith('data:') or ALine.StartsWith('event:') or
    ALine.StartsWith('id:') or ALine.StartsWith('retry:') or
    ALine.StartsWith(':');
end;

{ TMRRouter }

constructor TMRRouter.Create(AConfig: TMRConfig; ARegistry: TMRRegistry; ALogger: TMRLogger);
begin
  inherited Create;
  FConfig := AConfig;
  FRegistry := ARegistry;
  FLogger := ALogger;
end;

function TMRRouter.UpstreamModelFor(APlan: TMRPlan; const AReq: TMRRequest): string;
begin
  // plan 明确声明支持该模型时用客户端的模型名；否则退回 plan 的默认模型。
  // 这样别名可以映射到渠道模型，而同一 plan 的多个模型也不会被 default_model 覆盖。
  if APlan.SupportsModel(AReq.RawModel) then
    Result := AReq.RawModel
  else if Trim(APlan.DefaultModel) <> '' then
    Result := APlan.DefaultModel
  else
    Result := AReq.RawModel;
end;

class function TMRRouter.BuildBody(APlan: TMRPlan; const AReq: TMRRequest;
  const AModel: string): string;
begin
  if APlan.Wire = wfAnthropic then
    Result := BuildAnthropicMessagesRequest(AReq, AModel, AReq.Stream)
  else
    Result := BuildOpenAIChatRequest(AReq, AModel, AReq.Stream);
end;

class function TMRRouter.ParseBody(APlan: TMRPlan; const ABody: string;
  out AResp: TMRResponse; out AError: string): Boolean;
begin
  if APlan.Wire = wfAnthropic then
    Result := ParseAnthropicMessagesResponse(ABody, AResp, AError)
  else
    Result := ParseOpenAIChatResponse(ABody, AResp, AError);
end;

procedure TMRRouter.LogRequestDone(const AModel: string; AOk: Boolean;
  AStatus, AAttempts: Integer; const APlanId: string; ALatencyMs: Int64;
  AInputTokens, AOutputTokens: Integer);
var
  LogObj: TJSONObject;
begin
  LogObj := TJSONObject.Create;
  LogObj.AddPair('model', AModel);
  LogObj.AddPair('ok', TJSONBool.Create(AOk));
  LogObj.AddPair('status', TJSONNumber.Create(AStatus));
  LogObj.AddPair('plan', APlanId);
  LogObj.AddPair('attempts', TJSONNumber.Create(AAttempts));
  LogObj.AddPair('latency_ms', TJSONNumber.Create(ALatencyMs));
  LogObj.AddPair('input_tokens', TJSONNumber.Create(AInputTokens));
  LogObj.AddPair('output_tokens', TJSONNumber.Create(AOutputTokens));
  FLogger.Info('request_done', LogObj);
end;

procedure TMRRouter.LogPlanSkipped(const APlanId, AReason: string);
var
  LogObj: TJSONObject;
begin
  LogObj := TJSONObject.Create;
  LogObj.AddPair('plan', APlanId);
  LogObj.AddPair('reason', AReason);
  FLogger.Warn('plan_skipped', LogObj);
end;

procedure TMRRouter.LogClientGone(const APlanId, AModel: string; AEmitted: Boolean);
var
  LogObj: TJSONObject;
begin
  LogObj := TJSONObject.Create;
  LogObj.AddPair('plan', APlanId);
  LogObj.AddPair('model', AModel);
  LogObj.AddPair('emitted', TJSONBool.Create(AEmitted));
  FLogger.Info('client_disconnected', LogObj);
end;

function TMRRouter.Execute(const AReq: TMRRequest): TMRRouteResult;
var
  RTs: TArray<TMRPlanRuntime>;
  I, Attempts, Remaining, PerTimeout: Integer;
  Deadline, StartAt, AttemptStart: TDateTime;
  Model, Path, Body, SkipReason, ParseErr: string;
  HR: TMRHttpResult;
  Resp: TMRResponse;
  RT: TMRPlanRuntime;
  LogObj: TJSONObject;
begin
  Result := Default(TMRRouteResult);
  StartAt := Now;
  try
    RTs := FRegistry.Candidates(AReq.RawModel);
    if Length(RTs) = 0 then
    begin
      Result.ErrorStatus := 404;
      Result.ErrorType := 'model_not_found';
      Result.ErrorMessage := Format('没有启用的 plan 提供模型 "%s"', [AReq.RawModel]);
      Exit;
    end;

    Deadline := IncMillisecond(StartAt, FConfig.TotalTimeoutMs);
    Attempts := 0;

    for I := 0 to High(RTs) do
    begin
      RT := RTs[I];
      if RT = nil then
        Continue;
      if Attempts >= FConfig.MaxAttempts then
        Break;

      if not RT.TryAcquire(Now, SkipReason) then
      begin
        LogPlanSkipped(RT.Plan.Id, SkipReason);
        Continue;
      end;

      Inc(Attempts);
      Result.Attempts := Attempts;
      Result.PlanId := RT.Plan.Id;

      Remaining := MilliSecondsBetween(Deadline, Now);
      if Remaining <= 0 then
      begin
        Result.ErrorStatus := 504;
        Result.ErrorType := 'router_timeout';
        Result.ErrorMessage := '请求总超时预算已耗尽';
        Break;
      end;

      PerTimeout := RT.Plan.TimeoutMs;
      if (PerTimeout <= 0) or (PerTimeout > Remaining) then
        PerTimeout := Remaining;

      Model := UpstreamModelFor(RT.Plan, AReq);
      Path := MRPathForWire(RT.Plan.Wire);
      Body := BuildBody(RT.Plan, AReq, Model);

      AttemptStart := Now;
      HR := TMRUpstreamClient.PostJson(RT.Plan, Path, Body, PerTimeout);

      LogObj := TJSONObject.Create;
      LogObj.AddPair('plan', RT.Plan.Id);
      LogObj.AddPair('wire', MRWireToText(RT.Plan.Wire));
      LogObj.AddPair('model', Model);
      LogObj.AddPair('upstream_status', TJSONNumber.Create(HR.StatusCode));
      LogObj.AddPair('timeout_ms', TJSONNumber.Create(PerTimeout));
      LogObj.AddPair('attempt', TJSONNumber.Create(Attempts));
      LogObj.AddPair('latency_ms', TJSONNumber.Create(MilliSecondsBetween(Now, AttemptStart)));
      if not HR.Completed then
        LogObj.AddPair('error', HR.ErrorMessage);
      FLogger.Info('upstream_attempt', LogObj);

      if FLogger.LogBodies then
      begin
        LogObj := TJSONObject.Create;
        LogObj.AddPair('plan', RT.Plan.Id);
        LogObj.AddPair('status', TJSONNumber.Create(HR.StatusCode));
        LogObj.AddPair('body', HR.Body);
        FLogger.Debug('upstream_response', LogObj);
      end;

      if not HR.Completed then
      begin
        RT.NoteFailure(0);
        Result.ErrorStatus := 502;
        Result.ErrorType := 'upstream_unreachable';
        Result.ErrorMessage := '上游连接失败：' + HR.ErrorMessage;
        Continue;
      end;

      if (HR.StatusCode >= 200) and (HR.StatusCode <= 299) then
      begin
        if ParseBody(RT.Plan, HR.Body, Resp, ParseErr) then
        begin
          RT.NoteSuccess;
          if Resp.Usage.Total > 0 then
            RT.AddTokens(Resp.Usage.Total);
          Result.Ok := True;
          Result.Response := Resp;
          Result.ErrorStatus := 0;
          Result.ErrorType := '';
          Result.ErrorMessage := '';
          Break;
        end;
        RT.NoteFailure(0);
        Result.ErrorStatus := 502;
        Result.ErrorType := 'bad_upstream_response';
        Result.ErrorMessage := ParseErr;
        Continue;
      end;

      // 非 2xx：只有可重试状态才惩罚 plan；400/422 这类请求问题不冷却
      if MRIsRetryableStatus(HR.StatusCode) then
        RT.NoteFailure(HR.StatusCode);
      Result.ErrorStatus := NormalizeClientStatus(HR.StatusCode);
      Result.ErrorType := 'upstream_error';
      Result.ErrorMessage := ExtractErrorMessage(HR.Body);

      if not MRIsRetryableStatus(HR.StatusCode) then
        Break;
    end;

    if (not Result.Ok) and (Result.ErrorStatus = 0) then
    begin
      Result.ErrorStatus := 503;
      Result.ErrorType := 'no_available_plan';
      Result.ErrorMessage := '所有候选 plan 均不可用（限流/冷却/未启用）';
    end;
  finally
    Result.LatencyMs := MilliSecondsBetween(Now, StartAt);
    if Result.Ok then
      LogRequestDone(AReq.RawModel, True, 200, Result.Attempts, Result.PlanId,
        Result.LatencyMs, Result.Response.Usage.InputTokens,
        Result.Response.Usage.OutputTokens)
    else
      LogRequestDone(AReq.RawModel, False, Result.ErrorStatus, Result.Attempts,
        Result.PlanId, Result.LatencyMs, 0, 0);
  end;
end;

function TMRRouter.ExecuteStream(const AReq: TMRRequest; const ARawBody: string;
  AWire: TMRWireFormat; const AOnChunk: TMRChunkProc;
  out AStatus: Integer; out AErrorType, AErrorMessage, APlanId: string;
  out AClientGone: Boolean): Boolean;
var
  RTs: TArray<TMRPlanRuntime>;
  I, Attempts, Remaining, PerTimeout, StatusCode, LastStatus: Integer;
  Deadline, StartAt, AttemptStart: TDateTime;
  Model, Path, Body, SkipReason, NetErr, Line, ErrBody: string;
  RT: TMRPlanRuntime;
  Emitted, CrossWire, UpstreamAborted, ClientGone: Boolean;
  Translator: TMRStreamTranslator;
  LogObj: TJSONObject;
begin
  Result := False;
  AStatus := 502;
  AErrorType := 'upstream_error';
  AErrorMessage := '';
  APlanId := '';
  AClientGone := False;
  ClientGone := False;
  Attempts := 0;
  StartAt := Now;

  try
    RTs := FRegistry.Candidates(AReq.RawModel);
    if Length(RTs) = 0 then
    begin
      AStatus := 404;
      AErrorType := 'model_not_found';
      AErrorMessage := Format('没有启用的 plan 提供模型 "%s"', [AReq.RawModel]);
      Exit;
    end;

    Deadline := IncMillisecond(StartAt, FConfig.TotalTimeoutMs);
    Attempts := 0;
    LastStatus := 0;

    for I := 0 to High(RTs) do
    begin
      RT := RTs[I];
      if RT = nil then
        Continue;
      if Attempts >= FConfig.MaxAttempts then
        Break;

      if not RT.TryAcquire(Now, SkipReason) then
      begin
        LogPlanSkipped(RT.Plan.Id, SkipReason);
        Continue;
      end;

      Inc(Attempts);
      APlanId := RT.Plan.Id;

      Remaining := MilliSecondsBetween(Deadline, Now);
      if Remaining <= 0 then
      begin
        AStatus := 504;
        AErrorType := 'router_timeout';
        AErrorMessage := '请求总超时预算已耗尽';
        Exit;
      end;

      PerTimeout := RT.Plan.TimeoutMs;
      if (PerTimeout <= 0) or (PerTimeout > Remaining) then
        PerTimeout := Remaining;

      CrossWire := RT.Plan.Wire <> AWire;
      Model := UpstreamModelFor(RT.Plan, AReq);
      Path := MRPathForWire(RT.Plan.Wire);
      if CrossWire then
        // 跨协议必须按统一模型重建请求体；同协议保留客户端原始字段
        Body := BuildBody(RT.Plan, AReq, Model)
      else
        Body := PatchModelField(ARawBody, Model);

      Emitted := False;
      ErrBody := '';
      UpstreamAborted := False;
      AttemptStart := Now;
      Translator := nil;

      if CrossWire then
        Translator := TMRStreamTranslator.Create(AWire, RT.Plan.Wire, AReq.RawModel,
          function(const AText: string): Boolean
          begin
            if ClientGone then
            begin
              Result := False;
              Exit;
            end;
            Result := AOnChunk(AText);
            if not Result then
              ClientGone := True;
          end);

      try
        TMRUpstreamClient.PostStream(RT.Plan, Path, Body, PerTimeout,
          function(const AText: string): Boolean
          begin
            if ClientGone then
            begin
              Result := False;
              Exit;
            end;

            if Translator <> nil then
            begin
              Line := Trim(AText);
              if (Line <> '') and (not IsSseLine(Line)) then
              begin
                ErrBody := ErrBody + AText;
                Result := True;
                Exit;
              end;
              Result := Translator.FeedLine(AText);
            end
            else
            begin
              Line := Trim(AText);
              if Line = '' then
              begin
                if Emitted then
                  Result := AOnChunk(AText)
                else
                  Result := True;
              end
              else if IsSseLine(Line) then
              begin
                Emitted := True;
                Result := AOnChunk(AText);
              end
              else
              begin
                ErrBody := ErrBody + AText;
                Result := True;
              end;
            end;

            if not Result then
              ClientGone := True;
          end,
          StatusCode, NetErr, UpstreamAborted);

        if (not ClientGone) and (not UpstreamAborted) and
          (StatusCode >= 200) and (StatusCode <= 299) and (Translator <> nil) then
          if not Translator.Finish then
            ClientGone := True;

        if Translator <> nil then
          Emitted := Translator.Emitted;
      finally
        Translator.Free;
      end;

      if ClientGone or UpstreamAborted then
      begin
        AClientGone := True;
        AStatus := 499;
        AErrorType := 'client_disconnected';
        AErrorMessage := '客户端已断开';
        LogClientGone(RT.Plan.Id, Model, Emitted);
        Exit;
      end;

      if StatusCode <> 0 then
        LastStatus := StatusCode;

      LogObj := TJSONObject.Create;
      LogObj.AddPair('plan', RT.Plan.Id);
      LogObj.AddPair('wire', MRWireToText(RT.Plan.Wire));
      LogObj.AddPair('model', Model);
      LogObj.AddPair('upstream_status', TJSONNumber.Create(StatusCode));
      LogObj.AddPair('timeout_ms', TJSONNumber.Create(PerTimeout));
      LogObj.AddPair('attempt', TJSONNumber.Create(Attempts));
      LogObj.AddPair('latency_ms', TJSONNumber.Create(MilliSecondsBetween(Now, AttemptStart)));
      if StatusCode = 0 then
        LogObj.AddPair('error', NetErr);
      FLogger.Info('upstream_attempt', LogObj);

      if FLogger.LogBodies and (ErrBody <> '') then
      begin
        LogObj := TJSONObject.Create;
        LogObj.AddPair('plan', RT.Plan.Id);
        LogObj.AddPair('status', TJSONNumber.Create(StatusCode));
        LogObj.AddPair('body', ErrBody);
        FLogger.Debug('upstream_response', LogObj);
      end;

      if StatusCode = 0 then
      begin
        RT.NoteFailure(0);
        AStatus := 502;
        AErrorType := 'upstream_unreachable';
        AErrorMessage := '上游连接失败：' + NetErr;
        // 已经向客户端写出过事件，不能再换 plan
        if Emitted then
          Exit;
        Continue;
      end;

      if (StatusCode >= 200) and (StatusCode <= 299) then
      begin
        if Emitted then
        begin
          RT.NoteSuccess;
          AStatus := 200;
          AErrorType := '';
          AErrorMessage := '';
          Result := True;
          Exit;
        end;
        RT.NoteFailure(0);
        AStatus := 502;
        AErrorType := 'empty_stream';
        AErrorMessage := '上游返回 200 但没有 SSE 数据';
        Continue;
      end;

      if MRIsRetryableStatus(StatusCode) then
        RT.NoteFailure(StatusCode);
      AStatus := NormalizeClientStatus(StatusCode);
      AErrorType := 'upstream_error';
      AErrorMessage := ExtractErrorMessage(ErrBody);

      if Emitted then
        Exit;
      if not MRIsRetryableStatus(StatusCode) then
        Exit;
    end;

    if not Result then
    begin
      if AErrorMessage = '' then
      begin
        if Attempts = 0 then
        begin
          AStatus := 503;
          AErrorType := 'no_available_plan';
          AErrorMessage := '所有候选 plan 均不可用（限流/冷却/未启用）';
        end
        else
        begin
          if LastStatus = 0 then
            AStatus := 502
          else
            AStatus := NormalizeClientStatus(LastStatus);
          AErrorType := 'no_available_plan';
          AErrorMessage := '所有候选 plan 均失败';
        end;
      end;
    end;
  finally
    LogRequestDone(AReq.RawModel, Result, AStatus, Attempts, APlanId,
      MilliSecondsBetween(Now, StartAt), 0, 0);
  end;
end;

end.
