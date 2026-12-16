unit MR.Logger;

{ 结构化日志：控制台 + 按天滚动的 JSONL 文件。
  约定：所有 Log 方法的 AData 所有权转移给 Logger，调用方不要再次释放。 }

interface

uses
  System.SysUtils,
  System.Classes,
  System.JSON,
  System.SyncObjs,
  System.DateUtils,
  System.IOUtils;

type
  TMRLogLevel = (llDebug, llInfo, llWarn, llError);

  TMRLogger = class
  private
    FLock: TCriticalSection;
    FDir: string;
    FMinLevel: TMRLogLevel;
    FLogBodies: Boolean;
    procedure Emit(ALevel: TMRLogLevel; const AEvent: string; AData: TJSONObject);
  public
    constructor Create(const ADir, ALevel: string; ALogBodies: Boolean);
    destructor Destroy; override;
    procedure Debug(const AEvent: string; AData: TJSONObject = nil);
    procedure Info(const AEvent: string; AData: TJSONObject = nil);
    procedure Warn(const AEvent: string; AData: TJSONObject = nil);
    procedure Error(const AEvent: string; AData: TJSONObject = nil);
    property LogBodies: Boolean read FLogBodies;
  end;

function MRLevelFromText(const AText: string): TMRLogLevel;
function MRLevelToText(ALevel: TMRLogLevel): string;

implementation

function MRLevelFromText(const AText: string): TMRLogLevel;
var
  S: string;
begin
  S := LowerCase(Trim(AText));
  if S = 'debug' then
    Result := llDebug
  else if (S = 'warn') or (S = 'warning') then
    Result := llWarn
  else if S = 'error' then
    Result := llError
  else
    Result := llInfo;
end;

function MRLevelToText(ALevel: TMRLogLevel): string;
begin
  case ALevel of
    llDebug: Result := 'debug';
    llWarn: Result := 'warn';
    llError: Result := 'error';
  else
    Result := 'info';
  end;
end;

procedure AppendUtf8NoBom(const APath, AText: string);
var
  FS: TFileStream;
  Bytes: TBytes;
begin
  Bytes := TEncoding.UTF8.GetBytes(AText);
  if FileExists(APath) then
    FS := TFileStream.Create(APath, fmOpenWrite or fmShareDenyWrite)
  else
    FS := TFileStream.Create(APath, fmCreate);
  try
    FS.Seek(0, soEnd);
    if Length(Bytes) > 0 then
      FS.WriteBuffer(Bytes[0], Length(Bytes));
  finally
    FS.Free;
  end;
end;

{ TMRLogger }

constructor TMRLogger.Create(const ADir, ALevel: string; ALogBodies: Boolean);
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FDir := ADir;
  if FDir = '' then
    FDir := 'logs';
  FMinLevel := MRLevelFromText(ALevel);
  FLogBodies := ALogBodies;
  try
    TDirectory.CreateDirectory(FDir);
  except
    // 目录创建失败不应影响服务启动，退化为仅控制台输出
    FDir := '';
  end;
end;

destructor TMRLogger.Destroy;
begin
  FLock.Free;
  inherited Destroy;
end;

procedure TMRLogger.Emit(ALevel: TMRLogLevel; const AEvent: string; AData: TJSONObject);
var
  Line: TJSONObject;
  I: Integer;
  Text, FilePath, LevelText: string;
begin
  if Ord(ALevel) < Ord(FMinLevel) then
  begin
    AData.Free;
    Exit;
  end;

  LevelText := MRLevelToText(ALevel);
  Line := TJSONObject.Create;
  try
    Line.AddPair('ts', FormatDateTime('yyyy-mm-dd', Now) + 'T' +
      FormatDateTime('hh:nn:ss.zzz', Now));
    Line.AddPair('level', LevelText);
    Line.AddPair('event', AEvent);
    if AData <> nil then
      for I := 0 to AData.Count - 1 do
        Line.AddPair(AData.Pairs[I].JsonString.Value, AData.Pairs[I].JsonValue.Clone);
    Text := Line.ToJSON;
  finally
    Line.Free;
    AData.Free;
  end;

  FLock.Enter;
  try
    try
      WriteLn(FormatDateTime('hh:nn:ss.zzz', Now), ' [', LevelText, '] ', AEvent, ' ', Text);
    except
      // 控制台不可写时不影响请求
    end;
    if FDir <> '' then
    begin
      FilePath := TPath.Combine(FDir, 'modelrouter-' + FormatDateTime('yyyy-mm-dd', Now) + '.jsonl');
      try
        AppendUtf8NoBom(FilePath, Text + sLineBreak);
      except
        // 日志写盘失败不阻断请求
      end;
    end;
  finally
    FLock.Leave;
  end;
end;

procedure TMRLogger.Debug(const AEvent: string; AData: TJSONObject);
begin
  Emit(llDebug, AEvent, AData);
end;

procedure TMRLogger.Info(const AEvent: string; AData: TJSONObject);
begin
  Emit(llInfo, AEvent, AData);
end;

procedure TMRLogger.Warn(const AEvent: string; AData: TJSONObject);
begin
  Emit(llWarn, AEvent, AData);
end;

procedure TMRLogger.Error(const AEvent: string; AData: TJSONObject);
begin
  Emit(llError, AEvent, AData);
end;

end.
