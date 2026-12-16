program ModelRouter;

{ modelrouter —— 本地大模型网关
  用法：ModelRouter.exe [config.json]
  不带参数时依次查找当前目录、exe 同目录下的 config.json }

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  System.JSON,
  MR.Types,
  MR.Config,
  MR.Logger,
  MR.Routing,
  MR.Router,
  MR.Server;

function ResolveConfigPath(const AArg: string): string;
var
  Candidate: string;
begin
  if AArg <> '' then
    Exit(ExpandFileName(AArg));

  Candidate := ExpandFileName('config.json');
  if FileExists(Candidate) then
    Exit(Candidate);

  Candidate := TPath.Combine(ExtractFilePath(ParamStr(0)), 'config.json');
  if FileExists(Candidate) then
    Exit(Candidate);

  Result := ExpandFileName('config.json');
end;

function Run(const AConfigPath: string): Integer;
var
  Config: TMRConfig;
  Logger: TMRLogger;
  Registry: TMRRegistry;
  Router: TMRRouter;
  Server: TMRServer;
  ErrObj: TJSONObject;
begin
  Result := 0;
  try
    Config := TMRConfig.LoadFromFile(AConfigPath);
  except
    on E: Exception do
    begin
      WriteLn('配置加载失败：', E.Message);
      Exit(2);
    end;
  end;

  Logger := nil;
  Registry := nil;
  Router := nil;
  Server := nil;
  try
    Logger := TMRLogger.Create(Config.LogDir, Config.LogLevel, Config.LogBodies);
    Registry := TMRRegistry.Create(Config);
    Router := TMRRouter.Create(Config, Registry, Logger);
    Server := TMRServer.Create(Config, Registry, Router, Logger);
    Server.Run;
  except
    on E: Exception do
    begin
      if Logger <> nil then
      begin
        ErrObj := TJSONObject.Create;
        ErrObj.AddPair('message', E.ClassName + ': ' + E.Message);
        Logger.Error('fatal', ErrObj);
        WriteLn('启动失败：', E.Message);
      end
      else
        WriteLn('启动失败：', E.Message);
      Result := 1;
    end;
  end;

  Server.Free;
  Router.Free;
  Registry.Free;
  Logger.Free;
  Config.Free;
end;

var
  ConfigPath: string;
begin
  ConfigPath := ResolveConfigPath(ParamStr(1));
  WriteLn('modelrouter 0.1 - local llm gateway');
  WriteLn('配置文件：', ConfigPath);
  ExitCode := Run(ConfigPath);
end.
