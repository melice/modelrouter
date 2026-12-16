unit MR.Types;

{ 统一内部模型：与具体供应商无关的请求/响应抽象。
  OpenAI / Anthropic 两套协议都先解析成本单元的模型，再在出口处重新序列化，
  这样路由层只面对一种结构。 }

interface

uses
  System.SysUtils,
  System.Generics.Collections;

type
  /// 上游与客户端使用的线协议
  TMRWireFormat = (wfOpenAI, wfAnthropic);

  /// 统一角色
  TMRRole = (mrSystem, mrUser, mrAssistant, mrTool);

  /// 统一内容块类型
  TMRContentKind = (ckText, ckImageUrl, ckToolUse, ckToolResult);

  TMRFinishReason = (frStop, frLength, frToolUse, frContentFilter, frUnknown);

  TMRContentPart = record
    Kind: TMRContentKind;
    Text: string;
    ImageUrl: string;      // http(s) 地址或 data:image/...;base64,...
    ToolUseId: string;
    ToolName: string;
    ToolInputJson: string; // 工具入参，JSON 文本
    class function TextOf(const AText: string): TMRContentPart; static;
    class function ImageOf(const AUrl: string): TMRContentPart; static;
  end;

  TMRMessage = record
    Role: TMRRole;
    Content: TArray<TMRContentPart>;
    class function New(ARole: TMRRole): TMRMessage; static;
    procedure AddText(const AText: string);
    function PlainText: string;
  end;

  TMRToolDef = record
    Name: string;
    Description: string;
    InputSchemaJson: string; // JSON 对象文本
  end;

  TMRToolCall = record
    Id: string;
    Name: string;
    ArgumentsJson: string;
  end;

  TMRUsage = record
    InputTokens: Integer;
    OutputTokens: Integer;
    function Total: Integer;
  end;

  /// 内部请求。Stream 由入口协议决定，路由层原样透传。
  TMRRequest = record
    RawModel: string;      // 客户端请求里写的模型名（可被路由表当作别名）
    Messages: TArray<TMRMessage>;
    MaxTokens: Integer;
    Temperature: Double;
    TopP: Double;
    HasTemperature: Boolean;
    HasTopP: Boolean;
    Stop: TArray<string>;
    Stream: Boolean;
    Tools: TArray<TMRToolDef>;
  end;

  TMRResponse = record
    Id: string;
    Model: string;
    Text: string;
    ToolCalls: TArray<TMRToolCall>;
    FinishReason: TMRFinishReason;
    Usage: TMRUsage;
  end;

  /// 上游调用失败。StatusCode=0 表示网络层失败（连接/超时）。
  TMRUpstreamError = class(Exception)
  private
    FStatusCode: Integer;
    FRetryable: Boolean;
    FDetail: string;
  public
    constructor Create(const AMessage: string; AStatusCode: Integer;
      ARetryable: Boolean; const ADetail: string = '');
    property StatusCode: Integer read FStatusCode;
    property Retryable: Boolean read FRetryable;
    property Detail: string read FDetail;
  end;

function MRWireToText(AWire: TMRWireFormat): string;
function MRTextToWire(const AText: string; out AWire: TMRWireFormat): Boolean;
function MRRoleToOpenAI(ARole: TMRRole): string;
function MROpenAIToRole(const AText: string): TMRRole;
function MRRoleToAnthropic(ARole: TMRRole): string;
function MRFinishToOpenAI(AReason: TMRFinishReason): string;
function MRFinishToAnthropic(AReason: TMRFinishReason): string;
function MRIsRetryableStatus(AStatus: Integer): Boolean;
function MRPathForWire(AWire: TMRWireFormat): string;

implementation

{ TMRContentPart }

class function TMRContentPart.TextOf(const AText: string): TMRContentPart;
begin
  Result := Default(TMRContentPart);
  Result.Kind := ckText;
  Result.Text := AText;
end;

class function TMRContentPart.ImageOf(const AUrl: string): TMRContentPart;
begin
  Result := Default(TMRContentPart);
  Result.Kind := ckImageUrl;
  Result.ImageUrl := AUrl;
end;

{ TMRMessage }

class function TMRMessage.New(ARole: TMRRole): TMRMessage;
begin
  Result := Default(TMRMessage);
  Result.Role := ARole;
end;

procedure TMRMessage.AddText(const AText: string);
var
  N: Integer;
begin
  N := Length(Content);
  SetLength(Content, N + 1);
  Content[N] := TMRContentPart.TextOf(AText);
end;

function TMRMessage.PlainText: string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(Content) do
    if Content[I].Kind = ckText then
      Result := Result + Content[I].Text;
end;

{ TMRUsage }

function TMRUsage.Total: Integer;
begin
  Result := InputTokens + OutputTokens;
end;

{ TMRUpstreamError }

constructor TMRUpstreamError.Create(const AMessage: string; AStatusCode: Integer;
  ARetryable: Boolean; const ADetail: string);
begin
  inherited Create(AMessage);
  FStatusCode := AStatusCode;
  FRetryable := ARetryable;
  FDetail := ADetail;
end;

{ 工具函数 }

function MRWireToText(AWire: TMRWireFormat): string;
begin
  case AWire of
    wfAnthropic: Result := 'anthropic';
  else
    Result := 'openai';
  end;
end;

function MRTextToWire(const AText: string; out AWire: TMRWireFormat): Boolean;
var
  S: string;
begin
  S := LowerCase(Trim(AText));
  Result := True;
  if S = 'anthropic' then
    AWire := wfAnthropic
  else if S = 'openai' then
    AWire := wfOpenAI
  else
    Result := False;
end;

function MRRoleToOpenAI(ARole: TMRRole): string;
begin
  case ARole of
    mrSystem: Result := 'system';
    mrAssistant: Result := 'assistant';
    mrTool: Result := 'tool';
  else
    Result := 'user';
  end;
end;

function MROpenAIToRole(const AText: string): TMRRole;
var
  S: string;
begin
  S := LowerCase(AText);
  if (S = 'system') or (S = 'developer') then
    Result := mrSystem
  else if S = 'assistant' then
    Result := mrAssistant
  else if S = 'tool' then
    Result := mrTool
  else
    Result := mrUser;
end;

function MRRoleToAnthropic(ARole: TMRRole): string;
begin
  case ARole of
    mrAssistant: Result := 'assistant';
    mrTool, mrUser: Result := 'user';
  else
    Result := 'system'; // Anthropic 的 system 是顶层字段，由转换层提升
  end;
end;

function MRFinishToOpenAI(AReason: TMRFinishReason): string;
begin
  case AReason of
    frLength: Result := 'length';
    frToolUse: Result := 'tool_calls';
    frContentFilter: Result := 'content_filter';
    frStop: Result := 'stop';
  else
    Result := 'stop';
  end;
end;

function MRFinishToAnthropic(AReason: TMRFinishReason): string;
begin
  case AReason of
    frLength: Result := 'max_tokens';
    frToolUse: Result := 'tool_use';
    frStop: Result := 'end_turn';
    frContentFilter: Result := 'end_turn';
  else
    Result := 'end_turn';
  end;
end;

function MRIsRetryableStatus(AStatus: Integer): Boolean;
begin
  // 0 = 网络层失败；401/403/404 表示“这个 plan 用不了”，换下一个 plan 往往有效
  if AStatus = 0 then
    Exit(True);
  if AStatus >= 500 then
    Exit(True);
  case AStatus of
    401, 403, 404, 408, 409, 425, 429: Result := True;
  else
    Result := False;
  end;
end;

function MRPathForWire(AWire: TMRWireFormat): string;
begin
  // plan.base_url 必须已包含版本前缀，例如 https://api.openai.com/v1
  case AWire of
    wfAnthropic: Result := '/messages';
  else
    Result := '/chat/completions';
  end;
end;

end.
