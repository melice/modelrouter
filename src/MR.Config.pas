unit MR.Config;

{ 配置与 coding plan 登记模型。
  设计原则：一个 JSON 文件即可描述全部 plan 与路由，自用场景不引入数据库。 }

interface

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils,
  System.JSON,
  System.Generics.Collections,
  System.Generics.Defaults,
  MR.Types,
  MR.JsonUtil;

type
  /// 一条登记在册的 coding plan（一个账号 / 一份订阅）
  TMRPlan = class
  private
    FId: string;
    FDisplayName: string;
    FVendor: string;
    FWire: TMRWireFormat;
    FBaseUrl: string;
    FApiKey: string;
    FDefaultModel: string;
    FModels: TArray<string>;
    FPriority: Integer;
    FEnabled: Boolean;
    FTimeoutMs: Integer;
    FMaxRetries: Integer;
    FRpmLimit: Integer;
    FDailyTokenLimit: Int64;
    FExtraHeaders: TDictionary<string, string>;
  public
    constructor Create;
    destructor Destroy; override;
    /// 拼接上游 URL，base_url 需自带版本前缀（例如 https://api.openai.com/v1）
    function UpstreamUrl(const APath: string): string;
    function SupportsModel(const AModel: string): Boolean;
    property Id: string read FId write FId;
    property DisplayName: string read FDisplayName write FDisplayName;
    property Vendor: string read FVendor write FVendor;
    property Wire: TMRWireFormat read FWire write FWire;
    property BaseUrl: string read FBaseUrl write FBaseUrl;
    property ApiKey: string read FApiKey write FApiKey;
    property DefaultModel: string read FDefaultModel write FDefaultModel;
    property Models: TArray<string> read FModels write FModels;
    property Priority: Integer read FPriority write FPriority;
    property Enabled: Boolean read FEnabled write FEnabled;
    property TimeoutMs: Integer read FTimeoutMs write FTimeoutMs;
    property MaxRetries: Integer read FMaxRetries write FMaxRetries;
    property RpmLimit: Integer read FRpmLimit write FRpmLimit;
    property DailyTokenLimit: Int64 read FDailyTokenLimit write FDailyTokenLimit;
    property ExtraHeaders: TDictionary<string, string> read FExtraHeaders;
  end;

  TMRConfig = class
  private
    FSourcePath: string;
    FHost: string;
    FPort: Integer;
    FMaxThreads: Integer;
    FClientApiKey: string;
    FTotalTimeoutMs: Integer;
    FMaxAttempts: Integer;
    FLogDir: string;
    FLogLevel: string;
    FLogBodies: Boolean;
    FPlans: TObjectList<TMRPlan>;
    FRoutes: TDictionary<string, TArray<string>>;
    function FindPlan(const AId: string): TMRPlan;
  public
    constructor Create;
    destructor Destroy; override;
    class function LoadFromFile(const APath: string): TMRConfig;
    function PlanById(const AId: string): TMRPlan;
    /// 按路由表或 plan.models 给出有序候选（priority 降序，已剔除 disabled）
    function CandidatesForModel(const AModel: string): TArray<TMRPlan>;
    property SourcePath: string read FSourcePath;
    property Host: string read FHost;
    property Port: Integer read FPort;
    property MaxThreads: Integer read FMaxThreads;
    property ClientApiKey: string read FClientApiKey;
    property TotalTimeoutMs: Integer read FTotalTimeoutMs;
    property MaxAttempts: Integer read FMaxAttempts;
    property LogDir: string read FLogDir;
    property LogLevel: string read FLogLevel;
    property LogBodies: Boolean read FLogBodies;
    property Plans: TObjectList<TMRPlan> read FPlans;
  end;

implementation

{ TMRPlan }

constructor TMRPlan.Create;
begin
  inherited Create;
  FEnabled := True;
  FWire := wfOpenAI;
  FPriority := 0;
  FTimeoutMs := 60000;
  FMaxRetries := 0;
  FRpmLimit := 0;
  FDailyTokenLimit := 0;
  FExtraHeaders := TDictionary<string, string>.Create;
end;

destructor TMRPlan.Destroy;
begin
  FExtraHeaders.Free;
  inherited Destroy;
end;

function TMRPlan.UpstreamUrl(const APath: string): string;
var
  Base, P: string;
begin
  Base := Trim(FBaseUrl);
  P := Trim(APath);
  while (Base <> '') and (Base[Length(Base)] = '/') do
    Delete(Base, Length(Base), 1);
  if (P = '') then
    Exit(Base);
  if P[1] <> '/' then
    P := '/' + P;
  Result := Base + P;
end;

function TMRPlan.SupportsModel(const AModel: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if AModel = '' then
    Exit;
  if SameText(FDefaultModel, AModel) then
    Exit(True);
  for I := 0 to High(FModels) do
    if SameText(FModels[I], AModel) then
      Exit(True);
end;

{ TMRConfig }

constructor TMRConfig.Create;
begin
  inherited Create;
  FHost := '127.0.0.1';
  FPort := 8787;
  FMaxThreads := 32;
  FClientApiKey := 'local-dev-key';
  FTotalTimeoutMs := 120000;
  FMaxAttempts := 3;
  FLogDir := 'logs';
  FLogLevel := 'info';
  FLogBodies := False;
  FPlans := TObjectList<TMRPlan>.Create(True);
  FRoutes := TDictionary<string, TArray<string>>.Create;
end;

destructor TMRConfig.Destroy;
begin
  FRoutes.Free;
  FPlans.Free;
  inherited Destroy;
end;

function TMRConfig.FindPlan(const AId: string): TMRPlan;
var
  I: Integer;
begin
  for I := 0 to FPlans.Count - 1 do
    if SameText(FPlans[I].Id, AId) then
      Exit(FPlans[I]);
  Result := nil;
end;

function TMRConfig.PlanById(const AId: string): TMRPlan;
begin
  Result := FindPlan(AId);
end;

function TMRConfig.CandidatesForModel(const AModel: string): TArray<TMRPlan>;
var
  Ids: TArray<string>;
  I: Integer;
  List, Extra: TList<TMRPlan>;
  Seen: TDictionary<string, Boolean>;

  procedure AddTo(AList: TList<TMRPlan>; APlan: TMRPlan);
  begin
    if (APlan = nil) or (not APlan.Enabled) then
      Exit;
    if Seen.ContainsKey(LowerCase(APlan.Id)) then
      Exit;
    Seen.Add(LowerCase(APlan.Id), True);
    AList.Add(APlan);
  end;

begin
  Result := nil;
  List := TList<TMRPlan>.Create;
  Extra := TList<TMRPlan>.Create;
  Seen := TDictionary<string, Boolean>.Create;
  try
    // 1) alias 显式给出的顺序即失败转移顺序，不参与 priority 重排
    if FRoutes.TryGetValue(LowerCase(AModel), Ids) then
      for I := 0 to High(Ids) do
        AddTo(List, FindPlan(Ids[I]));

    // 2) 其余声明支持该模型的 plan，按 priority 降序追加
    for I := 0 to FPlans.Count - 1 do
      if FPlans[I].SupportsModel(AModel) then
        AddTo(Extra, FPlans[I]);

    if Extra.Count > 1 then
      Extra.Sort(TComparer<TMRPlan>.Construct(
        function(const L, R: TMRPlan): Integer
        begin
          Result := R.Priority - L.Priority;
        end));

    for I := 0 to Extra.Count - 1 do
      List.Add(Extra[I]);

    Result := List.ToArray;
  finally
    Seen.Free;
    Extra.Free;
    List.Free;
  end;
end;

{ 校验 }

function MRIsLoopbackHost(const AHost: string): Boolean;
var
  H: string;
begin
  H := LowerCase(Trim(AHost));
  Result := (H = '') or (H = '127.0.0.1') or (H = 'localhost') or
    (H = '::1') or (H = '[::1]');
end;

procedure ValidateConfig(AConfig: TMRConfig);
var
  I, J: Integer;
  Plan: TMRPlan;
  Ids: TArray<string>;
  Pair: TPair<string, TArray<string>>;
begin
  if (AConfig.FPort < 1) or (AConfig.FPort > 65535) then
    raise Exception.CreateFmt('server.port 必须在 1..65535 之间，当前为 %d', [AConfig.FPort]);
  if AConfig.FMaxThreads < 1 then
    raise Exception.Create('server.max_threads 必须大于 0');
  if AConfig.FTotalTimeoutMs < 1000 then
    raise Exception.Create('request.total_timeout_ms 不能小于 1000');
  if AConfig.FMaxAttempts < 1 then
    raise Exception.Create('request.max_attempts 必须大于 0');
  if (not MRIsLoopbackHost(AConfig.FHost)) and (Trim(AConfig.FClientApiKey) = '') then
    raise Exception.Create('监听非回环地址时必须设置 server.client_api_key');

  for I := 0 to AConfig.FPlans.Count - 1 do
  begin
    Plan := AConfig.FPlans[I];
    if Plan.Id = '' then
      raise Exception.CreateFmt('plans[%d] 缺少 id', [I]);
    for J := 0 to I - 1 do
      if SameText(AConfig.FPlans[J].Id, Plan.Id) then
        raise Exception.CreateFmt('plan id 重复：%s', [Plan.Id]);

    if not (Plan.BaseUrl.StartsWith('http://', True) or
      Plan.BaseUrl.StartsWith('https://', True)) then
      raise Exception.CreateFmt('plan "%s" 的 base_url 必须以 http:// 或 https:// 开头', [Plan.Id]);
    if Plan.TimeoutMs < 0 then
      raise Exception.CreateFmt('plan "%s" 的 timeout_ms 不能为负数', [Plan.Id]);
    if Plan.RpmLimit < 0 then
      raise Exception.CreateFmt('plan "%s" 的 rpm_limit 不能为负数', [Plan.Id]);
    if Plan.DailyTokenLimit < 0 then
      raise Exception.CreateFmt('plan "%s" 的 daily_token_limit 不能为负数', [Plan.Id]);
  end;

  for Pair in AConfig.FRoutes do
  begin
    Ids := Pair.Value;
    if Length(Ids) = 0 then
      raise Exception.CreateFmt('routes 中 alias "%s" 的 plans 不能为空', [Pair.Key]);
    for I := 0 to High(Ids) do
      if AConfig.FindPlan(Ids[I]) = nil then
        raise Exception.CreateFmt('routes 中 alias "%s" 引用了不存在的 plan "%s"',
          [Pair.Key, Ids[I]]);
  end;
end;

{ 解析 }

class function TMRConfig.LoadFromFile(const APath: string): TMRConfig;
var
  Raw: string;
  Root: TJSONValue;
  O, Srv, LogCfg, ReqCfg: TJSONObject;
  PlansArr, RoutesArr, ModelsArr: TJSONArray;
  Item, Route: TJSONObject;
  Plan: TMRPlan;
  Result0: TMRConfig;
  I, J: Integer;
  Wire: TMRWireFormat;
  Pair: TJSONPair;
  ExtraObj: TJSONObject;
  Ids: TArray<string>;
  S: string;
begin
  if not FileExists(APath) then
    raise Exception.CreateFmt('配置文件不存在：%s', [APath]);

  Raw := TFile.ReadAllText(APath, TEncoding.UTF8);
  if (Length(Raw) > 0) and (Raw[1] = #$FEFF) then
    Delete(Raw, 1, 1);
  Root := TJSONObject.ParseJSONValue(Raw);
  if not (Root is TJSONObject) then
  begin
    Root.Free;
    raise Exception.Create('配置文件根节点必须是 JSON 对象');
  end;

  Result0 := TMRConfig.Create;
  try
    Result0.FSourcePath := ExpandFileName(APath);
    O := TJSONObject(Root);

    Srv := MRJsonObj(O, 'server');
    if Srv <> nil then
    begin
      Result0.FHost := Trim(MRJsonStr(Srv, 'host', Result0.FHost));
      Result0.FPort := MRJsonInt(Srv, 'port', Result0.FPort);
      Result0.FMaxThreads := MRJsonInt(Srv, 'max_threads', Result0.FMaxThreads);
      Result0.FClientApiKey := MRJsonStr(Srv, 'client_api_key', Result0.FClientApiKey);
    end;
    if Result0.FHost = '' then
      Result0.FHost := '127.0.0.1';

    LogCfg := MRJsonObj(O, 'logging');
    if LogCfg <> nil then
    begin
      Result0.FLogDir := MRJsonStr(LogCfg, 'dir', Result0.FLogDir);
      Result0.FLogLevel := MRJsonStr(LogCfg, 'level', Result0.FLogLevel);
      Result0.FLogBodies := MRJsonBool(LogCfg, 'log_bodies', Result0.FLogBodies);
    end;

    ReqCfg := MRJsonObj(O, 'request');
    if ReqCfg <> nil then
    begin
      Result0.FTotalTimeoutMs := MRJsonInt(ReqCfg, 'total_timeout_ms', Result0.FTotalTimeoutMs);
      Result0.FMaxAttempts := MRJsonInt(ReqCfg, 'max_attempts', Result0.FMaxAttempts);
    end;

    PlansArr := MRJsonArr(O, 'plans');
    if PlansArr <> nil then
    begin
      for I := 0 to PlansArr.Count - 1 do
      begin
        if not (PlansArr.Items[I] is TJSONObject) then
          Continue;
        Item := TJSONObject(PlansArr.Items[I]);
        Plan := TMRPlan.Create;
        try
          Plan.Id := Trim(MRJsonStr(Item, 'id'));
          if Plan.Id = '' then
            raise Exception.CreateFmt('plans[%d] 缺少 id', [I]);
          Plan.DisplayName := MRJsonStr(Item, 'display_name', Plan.Id);
          Plan.Vendor := MRJsonStr(Item, 'vendor', '');
          if not MRTextToWire(MRJsonStr(Item, 'wire', 'openai'), Wire) then
            raise Exception.CreateFmt('plans[%d] 的 wire 只能是 openai / anthropic', [I]);
          Plan.Wire := Wire;
          Plan.BaseUrl := Trim(MRJsonStr(Item, 'base_url'));
          if Plan.BaseUrl = '' then
            raise Exception.CreateFmt('plans[%d] 缺少 base_url', [I]);
          Plan.ApiKey := Trim(MRJsonStr(Item, 'api_key'));
          Plan.DefaultModel := Trim(MRJsonStr(Item, 'default_model'));
          ModelsArr := MRJsonArr(Item, 'models');
          if ModelsArr <> nil then
          begin
            SetLength(Plan.Models, 0);
            for J := 0 to ModelsArr.Count - 1 do
            begin
              S := Trim(ModelsArr.Items[J].Value);
              if S = '' then
                Continue;
              SetLength(Plan.Models, Length(Plan.Models) + 1);
              Plan.Models[High(Plan.Models)] := S;
            end;
          end;
          Plan.Priority := MRJsonInt(Item, 'priority', 0);
          Plan.Enabled := MRJsonBool(Item, 'enabled', True);
          Plan.TimeoutMs := MRJsonInt(Item, 'timeout_ms', 60000);
          Plan.MaxRetries := MRJsonInt(Item, 'max_retries', 0);
          Plan.RpmLimit := MRJsonInt(Item, 'rpm_limit', 0);
          Plan.DailyTokenLimit := MRJsonInt64(Item, 'daily_token_limit', 0);
          ExtraObj := MRJsonObj(Item, 'extra_headers');
          if ExtraObj <> nil then
            for J := 0 to ExtraObj.Count - 1 do
            begin
              Pair := ExtraObj.Pairs[J];
              Plan.ExtraHeaders.AddOrSetValue(Pair.JsonString.Value, Pair.JsonValue.Value);
            end;
        except
          Plan.Free;
          raise;
        end;
        Result0.FPlans.Add(Plan);
      end;
    end;

    RoutesArr := MRJsonArr(O, 'routes');
    if RoutesArr <> nil then
    begin
      for I := 0 to RoutesArr.Count - 1 do
      begin
        if not (RoutesArr.Items[I] is TJSONObject) then
          Continue;
        Route := TJSONObject(RoutesArr.Items[I]);
        Ids := MRJsonStrArray(Route, 'plans');
        S := LowerCase(Trim(MRJsonStr(Route, 'alias')));
        if S <> '' then
        begin
          if Result0.FRoutes.ContainsKey(S) then
            raise Exception.CreateFmt('routes 中 alias 重复：%s', [S]);
          Result0.FRoutes.Add(S, Ids);
        end;
      end;
    end;

    if Result0.FPlans.Count = 0 then
      raise Exception.Create('配置里没有任何 plan，至少登记一条');

    ValidateConfig(Result0);
  except
    Result0.Free;
    raise;
  end;

  Root.Free;
  Result := Result0;
end;

end.
