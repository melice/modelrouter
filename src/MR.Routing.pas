unit MR.Routing;

{ plan 的运行期状态：限流、冷却、当日 token 计数。
   配置（静态）在 MR.Config.TMRPlan，运行期（动态）在这里。 }

interface

uses
  System.SysUtils,
  System.Math,
  System.DateUtils,
  System.SyncObjs,
  System.Generics.Collections,
  MR.Config,
  MR.Types;

type
  TMRPlanRuntime = class
  private
    FLock: TCriticalSection;
    FPlan: TMRPlan;
    FWindowStart: TDateTime;
    FWindowCount: Integer;
    FCooldownUntil: TDateTime;
    FDayKey: Integer;
    FDayTokens: Int64;
    FFailures: Integer;
    function DayKeyOf(const ANow: TDateTime): Integer;
  public
    constructor Create(APlan: TMRPlan);
    destructor Destroy; override;
    /// 通过则占用一次 RPM 配额
    function TryAcquire(const ANow: TDateTime; out AReason: string): Boolean;
    procedure NoteSuccess;
    procedure NoteFailure(AStatus: Integer);
    procedure AddTokens(ATokens: Integer);
    function CooldownSeconds(const ANow: TDateTime): Integer;
    property Plan: TMRPlan read FPlan;
    property DayTokens: Int64 read FDayTokens;
    property Failures: Integer read FFailures;
  end;

  TMRRegistry = class
  private
    FLock: TCriticalSection;
    FRuntimes: TObjectDictionary<string, TMRPlanRuntime>;
    FConfig: TMRConfig;
  public
    constructor Create(AConfig: TMRConfig);
    destructor Destroy; override;
    /// 有序候选：路由别名优先，其后按 priority 降序
    function Candidates(const AModel: string): TArray<TMRPlanRuntime>;
    function RuntimeById(const AId: string): TMRPlanRuntime;
    function PlanCount: Integer;
  end;

implementation

{ TMRPlanRuntime }

constructor TMRPlanRuntime.Create(APlan: TMRPlan);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FPlan := APlan;
  FWindowStart := Now;
  FWindowCount := 0;
  FCooldownUntil := 0;
  FDayKey := DayKeyOf(Now);
  FDayTokens := 0;
  FFailures := 0;
end;

destructor TMRPlanRuntime.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

function TMRPlanRuntime.DayKeyOf(const ANow: TDateTime): Integer;
var
  Y, M, D: Word;
begin
  DecodeDate(ANow, Y, M, D);
  Result := Y * 10000 + M * 100 + D;
end;

function TMRPlanRuntime.CooldownSeconds(const ANow: TDateTime): Integer;
begin
  FLock.Enter;
  try
    if FCooldownUntil > ANow then
      Result := Trunc((FCooldownUntil - ANow) * SecsPerDay) + 1
    else
      Result := 0;
  finally
    FLock.Leave;
  end;
end;

function TMRPlanRuntime.TryAcquire(const ANow: TDateTime; out AReason: string): Boolean;
const
  ONE_MINUTE = 1 / (24 * 60);
var
  Key: Integer;
begin
  FLock.Enter;
  try
    AReason := '';
    Result := False;

    if FCooldownUntil > ANow then
    begin
      AReason := Format('cooldown %ds', [Trunc((FCooldownUntil - ANow) * SecsPerDay) + 1]);
      Exit;
    end;

    if (ANow - FWindowStart) >= ONE_MINUTE then
    begin
      FWindowStart := ANow;
      FWindowCount := 0;
    end;

    Key := DayKeyOf(ANow);
    if Key <> FDayKey then
    begin
      FDayKey := Key;
      FDayTokens := 0;
    end;

    if (FPlan.RpmLimit > 0) and (FWindowCount >= FPlan.RpmLimit) then
    begin
      AReason := 'rpm_limit';
      Exit;
    end;

    if (FPlan.DailyTokenLimit > 0) and (FDayTokens >= FPlan.DailyTokenLimit) then
    begin
      AReason := 'daily_token_limit';
      Exit;
    end;

    Inc(FWindowCount);
    Result := True;
  finally
    FLock.Leave;
  end;
end;

procedure TMRPlanRuntime.NoteSuccess;
begin
  FLock.Enter;
  try
    FFailures := 0;
    FCooldownUntil := 0;
  finally
    FLock.Leave;
  end;
end;

procedure TMRPlanRuntime.NoteFailure(AStatus: Integer);
var
  Base, Seconds: Integer;
begin
  FLock.Enter;
  try
    Inc(FFailures);
    case AStatus of
      429: Base := 60;      // 被上游限流，长时间避让
      0: Base := 15;        // 网络不可达
      401, 403: Base := 120; // 密钥/额度问题，基本不会自愈
    else
      Base := 30;
    end;
    Seconds := Base * (1 shl Min(FFailures - 1, 3)); // 最长 8 倍
    if Seconds > 300 then
      Seconds := 300;
    FCooldownUntil := Now + Seconds / SecsPerDay;
  finally
    FLock.Leave;
  end;
end;

procedure TMRPlanRuntime.AddTokens(ATokens: Integer);
var
  Key: Integer;
begin
  if ATokens <= 0 then
    Exit;
  FLock.Enter;
  try
    Key := DayKeyOf(Now);
    if Key <> FDayKey then
    begin
      FDayKey := Key;
      FDayTokens := 0;
    end;
    Inc(FDayTokens, ATokens);
  finally
    FLock.Leave;
  end;
end;

{ TMRRegistry }

constructor TMRRegistry.Create(AConfig: TMRConfig);
var
  I: Integer;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FConfig := AConfig;
  FRuntimes := TObjectDictionary<string, TMRPlanRuntime>.Create([doOwnsValues]);
  for I := 0 to AConfig.Plans.Count - 1 do
    FRuntimes.AddOrSetValue(LowerCase(AConfig.Plans[I].Id), TMRPlanRuntime.Create(AConfig.Plans[I]));
end;

destructor TMRRegistry.Destroy;
begin
  FRuntimes.Free;
  FLock.Free;
  inherited Destroy;
end;

function TMRRegistry.RuntimeById(const AId: string): TMRPlanRuntime;
begin
  FLock.Enter;
  try
    if not FRuntimes.TryGetValue(LowerCase(AId), Result) then
      Result := nil;
  finally
    FLock.Leave;
  end;
end;

function TMRRegistry.PlanCount: Integer;
begin
  FLock.Enter;
  try
    Result := FRuntimes.Count;
  finally
    FLock.Leave;
  end;
end;

function TMRRegistry.Candidates(const AModel: string): TArray<TMRPlanRuntime>;
var
  Plans: TArray<TMRPlan>;
  I: Integer;
  RT: TMRPlanRuntime;
begin
  Result := nil;
  Plans := FConfig.CandidatesForModel(AModel);
  if Length(Plans) = 0 then
    Exit;
  SetLength(Result, Length(Plans));
  for I := 0 to High(Plans) do
  begin
    RT := RuntimeById(Plans[I].Id);
    Result[I] := RT;
  end;
end;

end.
