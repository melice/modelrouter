unit MR.JsonUtil;

{ 对 System.JSON 的一层薄封装：读取缺失字段时返回默认值，避免到处写 nil 判断。 }

interface

uses
  System.SysUtils,
  System.JSON,
  System.Generics.Collections;

function MRJsonStr(AObj: TJSONObject; const AName: string; const ADefault: string = ''): string;
function MRJsonInt(AObj: TJSONObject; const AName: string; ADefault: Integer = 0): Integer;
function MRJsonInt64(AObj: TJSONObject; const AName: string; ADefault: Int64 = 0): Int64;
function MRJsonNum(AObj: TJSONObject; const AName: string; ADefault: Double = 0): Double;
function MRJsonBool(AObj: TJSONObject; const AName: string; ADefault: Boolean = False): Boolean;
function MRJsonObj(AObj: TJSONObject; const AName: string): TJSONObject;
function MRJsonArr(AObj: TJSONObject; const AName: string): TJSONArray;
function MRJsonStrArray(AObj: TJSONObject; const AName: string): TArray<string>;
function MRJsonParseObject(const AText: string): TJSONObject;
function MRJsonParseArray(const AText: string): TJSONArray;
function MRJsonToText(AValue: TJSONValue): string;
function MRJsonCompact(AValue: TJSONValue): string;

implementation

function MRJsonStr(AObj: TJSONObject; const AName: string; const ADefault: string): string;
var
  V: TJSONValue;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;
  if V is TJSONString then
    Result := TJSONString(V).Value
  else if V is TJSONNull then
    Result := ADefault
  else
    Result := V.Value;
end;

function MRJsonInt(AObj: TJSONObject; const AName: string; ADefault: Integer): Integer;
var
  V: TJSONValue;
  S: string;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;
  S := Trim(V.Value);
  if not TryStrToInt(S, Result) then
    Result := ADefault;
end;

function MRJsonInt64(AObj: TJSONObject; const AName: string; ADefault: Int64): Int64;
var
  V: TJSONValue;
  S: string;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;
  S := Trim(V.Value);
  if not TryStrToInt64(S, Result) then
    Result := ADefault;
end;

function MRJsonNum(AObj: TJSONObject; const AName: string; ADefault: Double): Double;
var
  V: TJSONValue;
  S: string;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;
  S := Trim(V.Value);
  if not TryStrToFloat(S, Result, TFormatSettings.Invariant) then
    Result := ADefault;
end;

function MRJsonBool(AObj: TJSONObject; const AName: string; ADefault: Boolean): Boolean;
var
  V: TJSONValue;
begin
  Result := ADefault;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;
  if V is TJSONBool then
    Result := TJSONBool(V).AsBoolean
  else
    Result := SameText(Trim(V.Value), 'true');
end;

function MRJsonObj(AObj: TJSONObject; const AName: string): TJSONObject;
var
  V: TJSONValue;
begin
  Result := nil;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V is TJSONObject then
    Result := TJSONObject(V);
end;

function MRJsonArr(AObj: TJSONObject; const AName: string): TJSONArray;
var
  V: TJSONValue;
begin
  Result := nil;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V is TJSONArray then
    Result := TJSONArray(V);
end;

function MRJsonStrArray(AObj: TJSONObject; const AName: string): TArray<string>;
var
  Arr: TJSONArray;
  I: Integer;
  V: TJSONValue;
begin
  Result := nil;
  if AObj = nil then
    Exit;
  V := AObj.GetValue(AName);
  if V = nil then
    Exit;

  // 兼容“字符串或字符串数组”两种写法（OpenAI 的 stop 就是典型）
  if V is TJSONString then
  begin
    SetLength(Result, 1);
    Result[0] := TJSONString(V).Value;
    Exit;
  end;

  if not (V is TJSONArray) then
    Exit;
  Arr := TJSONArray(V);
  SetLength(Result, Arr.Count);
  for I := 0 to Arr.Count - 1 do
  begin
    if Arr.Items[I] is TJSONString then
      Result[I] := TJSONString(Arr.Items[I]).Value
    else
      Result[I] := Arr.Items[I].Value;
  end;
end;

function MRJsonParseObject(const AText: string): TJSONObject;
var
  V: TJSONValue;
begin
  Result := nil;
  V := TJSONObject.ParseJSONValue(AText);
  if V is TJSONObject then
    Result := TJSONObject(V)
  else
    V.Free;
end;

function MRJsonParseArray(const AText: string): TJSONArray;
var
  V: TJSONValue;
begin
  Result := nil;
  V := TJSONObject.ParseJSONValue(AText);
  if V is TJSONArray then
    Result := TJSONArray(V)
  else
    V.Free;
end;

function MRJsonToText(AValue: TJSONValue): string;
begin
  if AValue = nil then
    Result := ''
  else
    Result := AValue.ToJSON;
end;

function MRJsonCompact(AValue: TJSONValue): string;
begin
  if AValue = nil then
    Result := ''
  else
    Result := AValue.ToJSON;
end;

end.
