unit mx.MCP.Protocol;

interface

uses
  System.SysUtils, System.JSON,
  mx.MCP.Schema, mx.Types, mx.Errors, mx.Data.Pool;

const
  MCP_SERVER_NAME = 'mxLore';
  MCP_SERVER_VERSION = MXAI_VERSION;

  // JSON-RPC error codes
  JSONRPC_PARSE_ERROR      = -32700;
  JSONRPC_INVALID_REQUEST  = -32600;
  JSONRPC_METHOD_NOT_FOUND = -32601;
  JSONRPC_INVALID_PARAMS   = -32602;
  JSONRPC_INTERNAL_ERROR   = -32603;

type
  /// Valid JSON, but not a request object (JSONRPC_INVALID_REQUEST)
  EMxInvalidRequest = class(Exception);

  TMxJsonRpcRequest = record
    Method: string;
    Params: TJSONObject;  // borrowed, do NOT free
    Id: TJSONValue;       // borrowed, do NOT free
    IsNotification: Boolean;
  end;

  TMxMcpProtocol = class
  private
    FRegistry: TMxMcpRegistry;
    FPool: TMxConnectionPool;
    FLogger: IMxLogger;
    function HandleInitialize(const AParams: TJSONObject): TJSONObject;
    procedure LogInitializeClient(const AParams: TJSONObject;
      const AAnswered: string);
    function HandleToolsList: TJSONObject;
    function HandleToolsCall(const AParams: TJSONObject): string;
  public
    constructor Create(ARegistry: TMxMcpRegistry; APool: TMxConnectionPool;
      ALogger: IMxLogger);
    /// Parse raw JSON into a request record. Caller must free the returned
    /// TJSONObject in AOwned (the parsed root object that owns Params/Id).
    class function ParseRequest(const AJson: string;
      out AOwned: TJSONObject): TMxJsonRpcRequest;
    class function FormatResult(const AId: TJSONValue;
      AResult: TJSONObject): string;
    class function FormatResultRaw(const AId: TJSONValue;
      const ARawJson: string): string;
    class function FormatError(const AId: TJSONValue; ACode: Integer;
      const AMessage: string): string;
    /// True when AVersion is one of MXAI_PROTOCOL_VERSIONS.
    class function IsSupportedVersion(const AVersion: string): Boolean;
    /// Process a parsed request, return JSON-RPC response string.
    /// Returns empty string for notifications (no response needed).
    function ProcessRequest(const ARequest: TMxJsonRpcRequest): string;
  end;

implementation

uses
  System.Diagnostics, Data.DB, FireDAC.Comp.Client,
  mx.Tool.Registry, mx.Logic.AccessControl;

{ TMxMcpProtocol }

constructor TMxMcpProtocol.Create(ARegistry: TMxMcpRegistry;
  APool: TMxConnectionPool; ALogger: IMxLogger);
begin
  inherited Create;
  FRegistry := ARegistry;
  FPool := APool;
  FLogger := ALogger;
end;

class function TMxMcpProtocol.ParseRequest(const AJson: string;
  out AOwned: TJSONObject): TMxJsonRpcRequest;
var
  Root, IdVal: TJSONValue;
begin
  AOwned := nil;
  Result.Method := '';
  Result.Params := nil;
  Result.Id := nil;
  Result.IsNotification := True;

  Root := TJSONObject.ParseJSONValue(AJson);
  if Root = nil then
    raise Exception.Create('Invalid JSON');
  if not (Root is TJSONObject) then
  begin
    Root.Free;
    raise EMxInvalidRequest.Create('JSON-RPC request is not an object');
  end;
  AOwned := TJSONObject(Root);

  Result.Method := AOwned.GetValue<string>('method', '');

  // params is optional
  if AOwned.GetValue('params') is TJSONObject then
    Result.Params := AOwned.GetValue('params') as TJSONObject;

  // id presence determines request vs notification
  IdVal := AOwned.GetValue('id');
  if IdVal <> nil then
  begin
    Result.Id := IdVal;
    Result.IsNotification := False;
  end;
end;

class function TMxMcpProtocol.FormatResult(const AId: TJSONValue;
  AResult: TJSONObject): string;
var
  Resp: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    if (AId <> nil) and (not (AId is TJSONNull)) then
      Resp.AddPair('id', AId.Clone as TJSONValue)
    else
      Resp.AddPair('id', TJSONNull.Create);
    Resp.AddPair('result', AResult.Clone as TJSONObject);
    Result := Resp.ToJSON;
  finally
    Resp.Free;
  end;
end;

class function TMxMcpProtocol.FormatResultRaw(const AId: TJSONValue;
  const ARawJson: string): string;
var
  Resp: TJSONObject;
  RawVal: TJSONValue;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    if (AId <> nil) and (not (AId is TJSONNull)) then
      Resp.AddPair('id', AId.Clone as TJSONValue)
    else
      Resp.AddPair('id', TJSONNull.Create);
    // Parse raw JSON for the result
    RawVal := TJSONObject.ParseJSONValue(ARawJson);
    if RawVal <> nil then
      Resp.AddPair('result', RawVal)
    else
      Resp.AddPair('result', TJSONObject.Create.AddPair('text', ARawJson));
    Result := Resp.ToJSON;
  finally
    Resp.Free;
  end;
end;

class function TMxMcpProtocol.FormatError(const AId: TJSONValue;
  ACode: Integer; const AMessage: string): string;
var
  Resp, ErrObj: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    if (AId <> nil) and (not (AId is TJSONNull)) then
      Resp.AddPair('id', AId.Clone as TJSONValue)
    else
      Resp.AddPair('id', TJSONNull.Create);
    ErrObj := TJSONObject.Create;
    ErrObj.AddPair('code', TJSONNumber.Create(ACode));
    ErrObj.AddPair('message', AMessage);
    Resp.AddPair('error', ErrObj);
    Result := Resp.ToJSON;
  finally
    Resp.Free;
  end;
end;

class function TMxMcpProtocol.IsSupportedVersion(
  const AVersion: string): Boolean;
var
  Version: string;
begin
  Result := False;
  for Version in MXAI_PROTOCOL_VERSIONS do
    if Version = AVersion then
      Exit(True);
end;

// Logs which protocol version and client identity the client requested in
// initialize, so version upgrades can be judged on measured data.
// Values are client-controlled: control characters stripped, length capped.
procedure TMxMcpProtocol.LogInitializeClient(const AParams: TJSONObject;
  const AAnswered: string);

  function Clean(const S: string): string;
  var
    I: Integer;
  begin
    Result := Copy(S, 1, 200);
    for I := 1 to Length(Result) do
      if Result[I] < ' ' then
        Result[I] := ' ';
  end;

var
  ReqVersion, ClientInfo: string;
  V: TJSONValue;
begin
  // Diagnostics only: a malformed client payload must never fail initialize.
  try
    ReqVersion := '-';
    ClientInfo := '-';
    if AParams <> nil then
    begin
      V := AParams.GetValue('protocolVersion');
      if V <> nil then
        ReqVersion := V.Value;
      V := AParams.GetValue('clientInfo');
      if V <> nil then
        ClientInfo := V.ToJSON;
    end;
    FLogger.Log(mlInfo, 'MCP initialize: requested=' + Clean(ReqVersion) +
      ' answered=' + AAnswered + ' client=' + Clean(ClientInfo));
  except
    on E: Exception do
      FLogger.Log(mlDebug, 'MCP initialize log skipped: ' + E.Message);
  end;
end;

// Version negotiation (MCP lifecycle): a supported requested version is
// answered as is, anything else (unknown, missing, wrong type) with the latest.
function TMxMcpProtocol.HandleInitialize(
  const AParams: TJSONObject): TJSONObject;
var
  ServerInfo, Capabilities, ToolsCap: TJSONObject;
  Requested: TJSONValue;
  Answered: string;
begin
  Answered := MXAI_PROTOCOL_LATEST;
  if AParams <> nil then
  begin
    Requested := AParams.GetValue('protocolVersion');
    if (Requested is TJSONString) and IsSupportedVersion(Requested.Value) then
      Answered := Requested.Value;
  end;
  LogInitializeClient(AParams, Answered);

  Result := TJSONObject.Create;
  Result.AddPair('protocolVersion', Answered);

  ServerInfo := TJSONObject.Create;
  ServerInfo.AddPair('name', MCP_SERVER_NAME);
  ServerInfo.AddPair('version', MCP_SERVER_VERSION);
  Result.AddPair('serverInfo', ServerInfo);

  Capabilities := TJSONObject.Create;
  ToolsCap := TJSONObject.Create;
  Capabilities.AddPair('tools', ToolsCap);
  Result.AddPair('capabilities', Capabilities);

  // MCP spec: optional server instructions, shown to the client model.
  // Required for deferred-tool discovery in Claude Code (ToolSearch).
  Result.AddPair('instructions', MXAI_MCP_INSTRUCTIONS);
end;

function TMxMcpProtocol.HandleToolsList: TJSONObject;
begin
  Result := TJSONObject.Create;
  Result.AddPair('tools', FRegistry.ToToolListJSON);
end;

function TMxMcpProtocol.HandleToolsCall(const AParams: TJSONObject): string;
var
  ToolName: string;
  Arguments: TJSONObject;
  Handler: TMxToolHandler;
  ToolResult: TJSONObject;
  ResultText: string;
  Content: TJSONArray;
  ContentItem, ResultObj: TJSONObject;
  Compact: Boolean;
  SW: TStopwatch;
  LatencyMs, ResponseBytes: Integer;
  IsError: Boolean;
  ErrorCode: string;
begin
  if AParams = nil then
    raise EMxValidation.Create('Missing params for tools/call');

  ToolName := AParams.GetValue<string>('name', '');
  if ToolName = '' then
    raise EMxValidation.Create('Missing tool name');

  Handler := FRegistry.FindHandler(ToolName);
  if not Assigned(Handler) then
    raise EMxValidation.CreateFmt('Unknown tool: %s', [ToolName]);

  // Extract arguments (default empty object)
  var OwnsArguments := False;
  if (AParams.GetValue('arguments') <> nil) and
     (AParams.GetValue('arguments') is TJSONObject) then
    Arguments := AParams.GetValue('arguments') as TJSONObject
  else
  begin
    Arguments := TJSONObject.Create;
    OwnsArguments := True;
  end;

  // Extract compact flag from arguments
  Compact := False;
  if Arguments.GetValue('compact') <> nil then
    Compact := Arguments.GetValue<Boolean>('compact', False);

  // Execute via SafeExecute (handles auth, context, errors)
  SW := TStopwatch.StartNew;
  ToolResult := SafeExecute(Handler, Arguments, FPool, FLogger);
  try
    SW.Stop;
    LatencyMs := SW.ElapsedMilliseconds;

    if Compact then
      ResultText := StripCompactWrapper(ToolResult)
    else
      ResultText := ToolResultJson(ToolResult);

    ResponseBytes := TEncoding.UTF8.GetByteCount(ResultText);

    // Detect error in response. Previously checked for a top-level 'error'
    // key, but MxErrorResponse writes `{status:'error', code:X, message:Y}`
    // and never produces an 'error' key — so IsError was always False and
    // is_error/error_code columns in tool_call_log were always (0, NULL).
    // Fix inline with M3.11 because AR_ROLE_INSUFFICIENT needs real IsError.
    IsError := SameText(ToolResult.GetValue<string>('status', 'ok'), 'error');
    if IsError then
      ErrorCode := Copy(ToolResult.GetValue<string>('code', ''), 1, 30)
    else
      ErrorCode := '';

    // Central tool call logging (non-critical, reuses pooled connection from SafeExecute)
    try
      var Auth := MxGetThreadAuth;
      var SessionId := Arguments.GetValue<Integer>('session_id', 0);
      // FR#2936/Plan#3266 M3.11 — auth_reason derivation (sql/049 step 5).
      // ValidateKey populated Auth.AuthReason on success (AR_OK /
      // AR_KEY_EXPIRED_GRACE). Handler-level denials surface via
      // SafeExecute catching EMxAccessDenied and mapping to error_code
      // 'ACCESS_DENIED' — upgrade those to AR_ROLE_INSUFFICIENT. Unset falls
      // back to AR_OK for belt-and-suspenders (successful calls only reach
      // this path after mx.MCP.Server accepted the key).
      var AuthReason := Auth.AuthReason;
      if AuthReason = '' then
        AuthReason := AR_KEY_INVALID;  // Defensive: if ValidateKey never ran
      // Grace-period wins over role-insufficient: a grace key is read-only and
      // will naturally hit ACCESS_DENIED on writes — preserve the root-cause
      // signal (key-state) over the symptom (role-denial) for forensic clarity.
      if IsError and (ErrorCode = 'ACCESS_DENIED')
         and (AuthReason <> AR_KEY_EXPIRED_GRACE) then
        AuthReason := AR_ROLE_INSUFFICIENT;
      var LogCtx := FPool.AcquireContext;
      var LogQry := LogCtx.CreateQuery(
        'INSERT INTO tool_call_log (tool_name, session_id, developer_id, ' +
        '  response_bytes, latency_ms, is_error, error_code, auth_reason) ' +
        'VALUES (:tool, :sid, :dev, :bytes, :ms, :err, :ecode, :areason)');
      try
        LogQry.ParamByName('tool').AsWideString :=ToolName;
        if SessionId > 0 then
          LogQry.ParamByName('sid').AsInteger := SessionId
        else
        begin
          LogQry.ParamByName('sid').DataType := ftInteger;
          LogQry.ParamByName('sid').Clear;
        end;
        LogQry.ParamByName('dev').AsInteger := Auth.DeveloperId;
        LogQry.ParamByName('bytes').AsInteger := ResponseBytes;
        LogQry.ParamByName('ms').AsInteger := LatencyMs;
        LogQry.ParamByName('err').AsInteger := Ord(IsError);
        if IsError then
          LogQry.ParamByName('ecode').AsWideString :=ErrorCode
        else
        begin
          LogQry.ParamByName('ecode').DataType := ftString;
          LogQry.ParamByName('ecode').Clear;
        end;
        LogQry.ParamByName('areason').AsWideString :=AuthReason;
        LogQry.ExecSQL;
      finally
        LogQry.Free;
      end;
    except
      on E: Exception do
        FLogger.Log(mlDebug, 'Tool call log: ' + E.Message);
    end;
  finally
    ToolResult.Free;
  end;

  // Wrap in MCP tools/call response format:
  // { content: [{ type: "text", text: "<json>" }], isError: true }
  // isError only on failure: the client then hands the text to the model as a
  // tool error instead of a normal result.
  ContentItem := TJSONObject.Create;
  ContentItem.AddPair('type', 'text');
  ContentItem.AddPair('text', ResultText);

  Content := TJSONArray.Create;
  Content.Add(ContentItem);

  ResultObj := TJSONObject.Create;
  try
    ResultObj.AddPair('content', Content);
    if IsError then
      ResultObj.AddPair('isError', TJSONTrue.Create);
    Result := ResultObj.ToJSON;
  finally
    ResultObj.Free;
  end;
  if OwnsArguments then
    Arguments.Free;
end;

function TMxMcpProtocol.ProcessRequest(
  const ARequest: TMxJsonRpcRequest): string;
var
  InitResult, ListResult: TJSONObject;
  CallResultJson: string;
  CallResult: TJSONValue;
begin
  Result := '';

  // Notifications: no response
  if ARequest.IsNotification then
  begin
    FLogger.Log(mlDebug, 'MCP notification: ' + ARequest.Method);
    Exit;
  end;

  try
    if ARequest.Method = 'initialize' then
    begin
      InitResult := HandleInitialize(ARequest.Params);
      try
        Result := FormatResult(ARequest.Id, InitResult);
      finally
        InitResult.Free;
      end;
    end
    else if ARequest.Method = 'ping' then
    begin
      // MCP ping: empty result object
      InitResult := TJSONObject.Create;
      try
        Result := FormatResult(ARequest.Id, InitResult);
      finally
        InitResult.Free;
      end;
    end
    else if ARequest.Method = 'tools/list' then
    begin
      ListResult := HandleToolsList;
      try
        Result := FormatResult(ARequest.Id, ListResult);
      finally
        ListResult.Free;
      end;
    end
    else if ARequest.Method = 'tools/call' then
    begin
      CallResultJson := HandleToolsCall(ARequest.Params);
      // CallResultJson is already a JSON object string, parse and embed
      CallResult := TJSONObject.ParseJSONValue(CallResultJson);
      if CallResult <> nil then
      begin
        try
          Result := FormatResult(ARequest.Id, CallResult as TJSONObject);
        finally
          CallResult.Free;
        end;
      end
      else
        Result := FormatError(ARequest.Id, JSONRPC_INTERNAL_ERROR,
          'Failed to format tool result');
    end
    else
      Result := FormatError(ARequest.Id, JSONRPC_METHOD_NOT_FOUND,
        'Unknown method: ' + ARequest.Method);
  except
    on E: EMxValidation do
      Result := FormatError(ARequest.Id, JSONRPC_INVALID_PARAMS, E.Message);
    on E: Exception do
    begin
      FLogger.Log(mlError, 'MCP error: ' + E.Message);
      Result := FormatError(ARequest.Id, JSONRPC_INTERNAL_ERROR, E.Message);
    end;
  end;
end;

end.
