unit mx.MCP.Schema;

interface

uses
  System.SysUtils, System.JSON, System.Generics.Collections,
  mx.Types;

type
  TMxParamType = (mptString, mptInteger, mptBoolean, mptNumber, mptArray);

  TMxToolParam = record
    Name: string;
    ParamType: TMxParamType;
    Required: Boolean;
    Description: string;
  end;

  TMxToolDef = class
  private
    FName: string;
    FDescription: string;
    FHandler: TMxToolHandler;
    FParams: TList<TMxToolParam>;
    FAlwaysLoad: Boolean;
    FHasHints: Boolean;
    FReadOnlyHint: Boolean;
    FDestructiveHint: Boolean;
    FIdempotentHint: Boolean;
    FOpenWorldHint: Boolean;
  public
    constructor Create(const AName: string; AHandler: TMxToolHandler);
    destructor Destroy; override;
    function ToJSON: TJSONObject;
    procedure SetHints(AReadOnly, ADestructive, AIdempotent,
      AOpenWorld: Boolean);
    property Name: string read FName;
    property Description: string read FDescription write FDescription;
    property Handler: TMxToolHandler read FHandler;
    // Claude Code: tools/list _meta "anthropic/alwaysLoad" keeps this tool out
    // of tool-search deferral (code.claude.com/docs/en/mcp, per-tool _meta).
    property AlwaysLoad: Boolean read FAlwaysLoad write FAlwaysLoad;
  end;

  TMxMcpRegistry = class
  private
    FTools: TObjectList<TMxToolDef>;
    FCurrent: TMxToolDef;
  public
    constructor Create;
    destructor Destroy; override;
    // Fluent API
    function Add(const AName: string; AHandler: TMxToolHandler): TMxMcpRegistry;
    function Desc(const ADescription: string): TMxMcpRegistry;
    function Param(const AName: string; AType: TMxParamType;
      ARequired: Boolean; const ADesc: string): TMxMcpRegistry;
    function AlwaysLoad: TMxMcpRegistry;
    // Tool annotations (FR#24614). Exactly one of both per tool. They describe
    // what the handler really does, not its ACL level: a tool that needs only
    // read access can still write (e.g. mx_session_start).
    function ReadsOnly(AOpenWorld: Boolean = False): TMxMcpRegistry;
    function Writes(ADestructive, AIdempotent: Boolean;
      AOpenWorld: Boolean = False): TMxMcpRegistry;
    // Query
    function FindHandler(const AName: string): TMxToolHandler;
    function ToToolListJSON: TJSONArray;
    function ToolCount: Integer;
  end;

function ParamTypeToJsonType(AType: TMxParamType): string;

implementation

function ParamTypeToJsonType(AType: TMxParamType): string;
begin
  case AType of
    mptString:  Result := 'string';
    mptInteger: Result := 'integer';
    mptBoolean: Result := 'boolean';
    mptNumber:  Result := 'number';
    mptArray:   Result := 'array';
  else
    Result := 'string';
  end;
end;

{ TMxToolDef }

constructor TMxToolDef.Create(const AName: string; AHandler: TMxToolHandler);
begin
  inherited Create;
  FName := AName;
  FHandler := AHandler;
  FParams := TList<TMxToolParam>.Create;
end;

destructor TMxToolDef.Destroy;
begin
  FParams.Free;
  inherited;
end;

procedure TMxToolDef.SetHints(AReadOnly, ADestructive, AIdempotent,
  AOpenWorld: Boolean);
begin
  FHasHints := True;
  FReadOnlyHint := AReadOnly;
  FDestructiveHint := ADestructive;
  FIdempotentHint := AIdempotent;
  FOpenWorldHint := AOpenWorld;
end;

function TMxToolDef.ToJSON: TJSONObject;
var
  Schema, Props, ParamObj, Hints: TJSONObject;
  Req: TJSONArray;
  P: TMxToolParam;
begin
  Result := TJSONObject.Create;
  Result.AddPair('name', FName);
  Result.AddPair('description', FDescription);

  // inputSchema (JSON Schema)
  Schema := TJSONObject.Create;
  Schema.AddPair('type', 'object');

  Props := TJSONObject.Create;
  Req := TJSONArray.Create;

  for P in FParams do
  begin
    ParamObj := TJSONObject.Create;
    if P.ParamType = mptArray then
    begin
      ParamObj.AddPair('type', 'array');
      ParamObj.AddPair('items', TJSONObject.Create.AddPair('type', 'string'));
    end
    else
      ParamObj.AddPair('type', ParamTypeToJsonType(P.ParamType));
    ParamObj.AddPair('description', P.Description);
    Props.AddPair(P.Name, ParamObj);
    if P.Required then
      Req.Add(P.Name);
  end;

  Schema.AddPair('properties', Props);
  Schema.AddPair('required', Req);
  Result.AddPair('inputSchema', Schema);

  // All four are always sent: destructiveHint and openWorldHint default to
  // true when missing (MCP schema 2025-11-25, ToolAnnotations).
  if FHasHints then
  begin
    Hints := TJSONObject.Create;
    Hints.AddPair('readOnlyHint', TJSONBool.Create(FReadOnlyHint));
    Hints.AddPair('destructiveHint', TJSONBool.Create(FDestructiveHint));
    Hints.AddPair('idempotentHint', TJSONBool.Create(FIdempotentHint));
    Hints.AddPair('openWorldHint', TJSONBool.Create(FOpenWorldHint));
    Result.AddPair('annotations', Hints);
  end;

  if FAlwaysLoad then
    Result.AddPair('_meta',
      TJSONObject.Create.AddPair('anthropic/alwaysLoad', TJSONTrue.Create));
end;

{ TMxMcpRegistry }

constructor TMxMcpRegistry.Create;
begin
  inherited Create;
  FTools := TObjectList<TMxToolDef>.Create(True);
  FCurrent := nil;
end;

destructor TMxMcpRegistry.Destroy;
begin
  FTools.Free;
  inherited;
end;

function TMxMcpRegistry.Add(const AName: string;
  AHandler: TMxToolHandler): TMxMcpRegistry;
begin
  FCurrent := TMxToolDef.Create(AName, AHandler);
  FTools.Add(FCurrent);
  Result := Self;
end;

function TMxMcpRegistry.Desc(const ADescription: string): TMxMcpRegistry;
begin
  if Assigned(FCurrent) then
    FCurrent.Description := ADescription;
  Result := Self;
end;

function TMxMcpRegistry.Param(const AName: string; AType: TMxParamType;
  ARequired: Boolean; const ADesc: string): TMxMcpRegistry;
var
  P: TMxToolParam;
begin
  if Assigned(FCurrent) then
  begin
    P.Name := AName;
    P.ParamType := AType;
    P.Required := ARequired;
    P.Description := ADesc;
    FCurrent.FParams.Add(P);
  end;
  Result := Self;
end;

function TMxMcpRegistry.AlwaysLoad: TMxMcpRegistry;
begin
  if Assigned(FCurrent) then
    FCurrent.AlwaysLoad := True;
  Result := Self;
end;

function TMxMcpRegistry.ReadsOnly(AOpenWorld: Boolean): TMxMcpRegistry;
begin
  if Assigned(FCurrent) then
    FCurrent.SetHints(True, False, True, AOpenWorld);
  Result := Self;
end;

function TMxMcpRegistry.Writes(ADestructive, AIdempotent,
  AOpenWorld: Boolean): TMxMcpRegistry;
begin
  if Assigned(FCurrent) then
    FCurrent.SetHints(False, ADestructive, AIdempotent, AOpenWorld);
  Result := Self;
end;

function TMxMcpRegistry.FindHandler(const AName: string): TMxToolHandler;
var
  Tool: TMxToolDef;
begin
  Result := nil;
  for Tool in FTools do
    if SameText(Tool.Name, AName) then
      Exit(Tool.Handler);
end;

function TMxMcpRegistry.ToToolListJSON: TJSONArray;
var
  Tool: TMxToolDef;
begin
  Result := TJSONArray.Create;
  for Tool in FTools do
    Result.Add(Tool.ToJSON);
end;

function TMxMcpRegistry.ToolCount: Integer;
begin
  Result := FTools.Count;
end;

end.
