unit mx.MCP.Server;

interface

uses
  System.SysUtils, System.Classes, System.JSON, System.Math,
  Sparkle.HttpSys.Server,
  Sparkle.HttpServer.Module,
  Sparkle.HttpServer.Context,
  Sparkle.Middleware.Cors,
  Data.DB, FireDAC.Comp.Client,
  mx.Types, mx.Config, mx.Log, mx.Data.Pool, mx.Auth, mx.Errors,
  mx.MCP.Schema, mx.MCP.Protocol, mx.Logic.AccessControl,
  mx.Logic.AgentMessaging, mx.Logic.RateLimit,
  mx.Logic.Settings, mx.Data.Settings, mx.Net.ClientIp;

type
  TMxMcpApiModule = class(THttpServerModule)
  private
    FPool: TMxConnectionPool;
    FAuth: TMxAuthManager;
    FLogger: IMxLogger;
    FProtocol: TMxMcpProtocol;
    FAllowUrlApiKey: Boolean;
    FSettings: TMxSettingsCache;     // not owned, freed by TMxMcpServer
    FWhoAmIFailLimit: TMxRateLimit;  // failed whoami validations per peer IP
    function TrustedProxies: string;
    function OriginAllowed(const C: THttpServerContext): Boolean;
    procedure HandleAgentInboxGet(const C: THttpServerContext;
      const AProject: string);
    procedure HandleAgentAckGet(const C: THttpServerContext;
      const AIds: string);
    procedure HandleWhoAmIGet(const C: THttpServerContext);
  protected
    procedure ProcessRequest(const C: THttpServerContext); override;
  public
    constructor Create(const ABaseUri: string; APool: TMxConnectionPool;
      AAuth: TMxAuthManager; ARegistry: TMxMcpRegistry;
      ALogger: IMxLogger; AAllowUrlApiKey: Boolean;
      ASettings: TMxSettingsCache); reintroduce;
    destructor Destroy; override;
  end;

  TMxMcpServer = class
  private
    FServer: THttpSysServer;
    FPool: TMxConnectionPool;
    FSettings: TMxSettingsCache;
    FLogger: IMxLogger;
    FPort: Integer;
    FBindAddress: string;
  public
    constructor Create(APool: TMxConnectionPool; AAuth: TMxAuthManager;
      ARegistry: TMxMcpRegistry; AConfig: TMxConfig; ALogger: IMxLogger);
    destructor Destroy; override;
    procedure Start;
    procedure Stop;
  end;

implementation

{ TMxMcpApiModule }

constructor TMxMcpApiModule.Create(const ABaseUri: string;
  APool: TMxConnectionPool; AAuth: TMxAuthManager;
  ARegistry: TMxMcpRegistry; ALogger: IMxLogger; AAllowUrlApiKey: Boolean;
  ASettings: TMxSettingsCache);
begin
  inherited Create(ABaseUri);
  FPool := APool;
  FAuth := AAuth;
  FLogger := ALogger;
  FAllowUrlApiKey := AAllowUrlApiKey;
  FSettings := ASettings;
  FProtocol := TMxMcpProtocol.Create(ARegistry, APool, ALogger);
  FWhoAmIFailLimit := TMxRateLimit.Create(10, 300);  // 10 failures / 5 min
end;

// connect.trusted_proxies: only these peers may set X-Forwarded-For (BR#19105).
function TMxMcpApiModule.TrustedProxies: string;
begin
  // Reload per request: the Admin UI writes to its own cache instance, so this
  // one would otherwise keep the boot-time value until restart (BR#19105 review).
  Result := '';
  if Assigned(FSettings) then
  begin
    FSettings.Invalidate;
    Result := FSettings.Get('connect.trusted_proxies');
  end;
end;

// Spec#24612 Req 7+8: MCP requires validating the Origin header (DNS rebinding).
// No Origin (every non-browser client) = allowed. connect.allowed_origins empty
// = log only; filled = every Origin outside the list is refused.
// Read straight from the DB, not through FSettings: a concurrent Invalidate can
// make the cache return '' for a moment, which here would mean "not armed".
function TMxMcpApiModule.OriginAllowed(const C: THttpServerContext): Boolean;
var
  Origin, LogOrigin, AllowedList, Entry: string;
  I: Integer;
begin
  Origin := '';
  C.Request.Headers.GetIfExists('Origin', Origin);
  Origin := Trim(Origin);
  if Origin = '' then
    Exit(True);

  // Client-controlled value: control characters stripped, length capped.
  LogOrigin := Copy(Origin, 1, 200);
  for I := 1 to Length(LogOrigin) do
    if LogOrigin[I] < ' ' then
      LogOrigin[I] := ' ';

  AllowedList := Trim(TMxSettingsData.GetSetting(FPool.AcquireContext,
    'connect.allowed_origins'));
  if AllowedList = '' then
  begin
    FLogger.Log(mlInfo, 'MCP origin (not enforced): ' + LogOrigin);
    Exit(True);
  end;

  for Entry in AllowedList.Split([',', ';', ' ', #9, #13, #10],
    TStringSplitOptions.ExcludeEmpty) do
    if SameText(Entry.TrimRight(['/']), Origin) then
      Exit(True);

  FLogger.Log(mlWarning, 'MCP origin refused: ' + LogOrigin);
  Result := False;
end;

destructor TMxMcpApiModule.Destroy;
begin
  FreeAndNil(FWhoAmIFailLimit);
  FreeAndNil(FProtocol);
  inherited;
end;

function ExtractQueryApiKey(const AQuery: string): string;
var
  KeyIdx, AmpIdx: Integer;
begin
  Result := '';
  KeyIdx := Pos('api_key=', LowerCase(AQuery));
  if KeyIdx > 0 then
  begin
    Result := Copy(AQuery, KeyIdx + 8, Length(AQuery));
    AmpIdx := Pos('&', Result);
    if AmpIdx > 0 then
      Result := Copy(Result, 1, AmpIdx - 1);
  end;
end;

// FR#2936/Plan#3266 M3.9+M3.10 — RFC7807 auth-failure responder with
// OAuth2-conformant WWW-Authenticate header on 401. Centralises the
// pattern so HandleMcpRequest (POST /mcp) and HandleAgentInboxGet
// (GET /mcp?agent_inbox=...) emit identical shapes. Keeps the 401 vs
// 403 semantics per RFC 6750: 401 = no/malformed credentials, 403 =
// credentials present but invalid/expired/revoked.
//
// Session 267 mxDesignChecker WARN#1 split: AReason is the Spec §I9
// domain-code (AR_* from mx.Types, drives `type` URI + `mxlore.reason`).
// The OAuth2 RFC6750 §3.1 challenge-code is DERIVED from AReason via
// MapReasonToOAuth2Challenge — clients get a spec-compliant body AND
// a spec-compliant Bearer challenge without the caller conflating them.
function MapReasonToOAuth2Challenge(const AReason: string): string;
begin
  // RFC 6750 §3.1 registers exactly three codes. Map domain-reasons into
  // this narrow set; unknown reasons omit the challenge-code entirely
  // (realm-only challenge — fail-closed).
  if (AReason = AR_KEY_INVALID)
     or (AReason = AR_KEY_EXPIRED)
     or (AReason = AR_KEY_REVOKED)
     or (AReason = AR_KEY_EXPIRED_GRACE) then
    Result := 'invalid_token'
  else if (AReason = AR_ROLE_INSUFFICIENT)
          or (AReason = AR_PROJECT_NOT_ASSIGNED)
          or (AReason = AR_WRITE_SCOPE_VIOLATION)
          or (AReason = AR_TOOL_NOT_WHITELISTED) then
    Result := 'insufficient_scope'
  else
    Result := '';  // realm-only challenge (no `error=` field)
end;

procedure SendAuthProblem(const C: THttpServerContext; AStatus: Integer;
  const AReason, ATitle, ADetail, ASuggestedAction: string);
var
  Body: TJSONObject;
  Bytes: TBytes;
  Challenge, ChallengeCode: string;
begin
  Body := MxRfc7807Response(AReason, ATitle, ADetail, AStatus,
    ASuggestedAction, '' {decision_basis reserved per AC-27});
  try
    Bytes := TEncoding.UTF8.GetBytes(Body.ToJSON);
  finally
    Body.Free;
  end;
  C.Response.StatusCode := AStatus;
  C.Response.Headers.SetValue('Content-Type', 'application/problem+json');
  if AStatus = 401 then
  begin
    // OAuth2 Bearer challenge (RFC 6750 §3.1). ChallengeCode is derived
    // from AReason — never from a caller-supplied string — so unknown
    // reasons produce a realm-only challenge (fail-closed).
    ChallengeCode := MapReasonToOAuth2Challenge(AReason);
    Challenge := 'Bearer realm="mxLore"';
    if ChallengeCode <> '' then
      Challenge := Challenge + ', error="' + ChallengeCode + '"';
    C.Response.Headers.SetValue('WWW-Authenticate', Challenge);
  end;
  C.Response.Close(Bytes);
end;

// FR#3835 — emit RFC7807 problem+json body on 5xx error paths so proxy + admin-
// UI consumers can distinguish causes (auth_state_invalid, server_error, ...)
// programmatically instead of seeing bare HTTP-500 with empty body. Mirrors
// SendAuthProblem shape without the WWW-Authenticate Bearer challenge (5xx
// responses do not advertise auth schemes per RFC 6750).
procedure SendInternalProblem(const C: THttpServerContext;
  const AReason, ATitle, ADetail: string);
var
  Body: TJSONObject;
  Bytes: TBytes;
begin
  Body := MxRfc7807Response(AReason, ATitle, ADetail, 500,
    '' {suggested_action}, '' {decision_basis});
  try
    Bytes := TEncoding.UTF8.GetBytes(Body.ToJSON);
  finally
    Body.Free;
  end;
  C.Response.StatusCode := 500;
  C.Response.Headers.SetValue('Content-Type', 'application/problem+json');
  C.Response.Close(Bytes);
end;

// Plan#17121 M1 — validate the key together with the proxy identity headers,
// shared by the MCP, inbox and ack endpoints so binding/logging stays in one
// place (TMxAuthManager.CheckDeviceBinding).
function ValidateRequestKey(AAuth: TMxAuthManager; const C: THttpServerContext;
  const AAuthHeader, ATrustedProxies: string): TMxAuthResult;
var
  DeviceId, ProxyVersion, Host: string;
begin
  DeviceId := '';
  ProxyVersion := '';
  C.Request.Headers.GetIfExists('X-Device-Id', DeviceId);
  C.Request.Headers.GetIfExists('X-Proxy-Version', ProxyVersion);
  // X-Forwarded-For is honored only from trusted proxies (BR#19105).
  Host := MxGetClientIp(C, ATrustedProxies);
  Result := AAuth.ValidateKey(AAuthHeader, DeviceId, ProxyVersion, Host);
end;

// FR#2936/Plan#3266 M3.4b — set X-Key-Expires-In header when the authenticated
// key has a finite expiry. Value = integer seconds remaining (analogous to
// HTTP Retry-After). Skipped when ExpiresAt=0 (unlimited key).
//
// FR#3517-#1 — during the 24h grace-period, emit X-Key-Grace-Expires-In with
// seconds until end-of-grace instead (the primary header would be negative
// and misleading). Clients that honour either header know to rotate urgently.
procedure SetKeyExpiryHeader(const C: THttpServerContext;
  const AAuth: TMxAuthResult);
var
  Secs, GraceSecs: Int64;
begin
  if AAuth.ExpiresAt <= 0 then
    Exit;
  // Trunc (not Round) so clients get a conservative "at most N seconds left"
  // reading — never one second past actual expiry due to banker's rounding.
  Secs := Trunc((AAuth.ExpiresAt - Now) * 86400);
  if Secs > 0 then
  begin
    C.Response.Headers.SetValue('X-Key-Expires-In', IntToStr(Secs));
    Exit;
  end;
  // Grace-period branch: ExpiresAt < Now, key is valid read-only for 24h
  // past expiry (see mx.Auth.ValidateKey M3.4 grace-downgrade). Seconds until
  // end-of-grace = (ExpiresAt + 24h - Now).
  if AAuth.AuthReason = AR_KEY_EXPIRED_GRACE then
  begin
    GraceSecs := Trunc((AAuth.ExpiresAt + 1.0 - Now) * 86400);
    // >= 0: auth layer admitted the request as grace, emit header even at
    // the exact 0-second boundary so the client knows "0s left" vs absent.
    if GraceSecs >= 0 then
      C.Response.Headers.SetValue('X-Key-Grace-Expires-In', IntToStr(GraceSecs));
  end;
end;

procedure TMxMcpApiModule.ProcessRequest(const C: THttpServerContext);
var
  AuthHeader, Body, ResponseJson, ProtocolHeader: string;
  AuthResult: TMxAuthResult;
  Bytes: TBytes;
  Request: TMxJsonRpcRequest;
  OwnedJson: TJSONObject;
  ResponseBytes: TBytes;
  ErrorCode: Integer;
  ErrorText: string;
begin
  ErrorCode := JSONRPC_INTERNAL_ERROR;
  ErrorText := 'Internal error';
  try
    // Before authentication and for every endpoint of this module
    if not OriginAllowed(C) then
    begin
      C.Response.StatusCode := 403;
      C.Response.Headers.SetValue('Content-Type', 'application/json');
      C.Response.Close(TEncoding.UTF8.GetBytes('{"error":"Origin not allowed"}'));
      Exit;
    end;

    // FR#19103 - GET /api/whoami: read-only identity check for the key
    if SameText(C.Request.Uri.AbsolutePath, '/api/whoami') then
    begin
      if C.Request.MethodType = THttpMethod.Get then
        HandleWhoAmIGet(C)
      else
      begin
        C.Response.StatusCode := 405;
        C.Response.Headers.SetValue('Allow', 'GET');
        C.Response.Close;
      end;
      Exit;
    end;

    // GET /mcp?agent_inbox=<project> — lightweight polling for proxy
    if C.Request.MethodType = THttpMethod.Get then
    begin
      var QS := C.Request.Uri.Query;
      var InboxIdx := Pos('agent_inbox=', LowerCase(QS));
      if InboxIdx > 0 then
      begin
        var InboxProject := Copy(QS, InboxIdx + 12, Length(QS));
        var AmpIdx := Pos('&', InboxProject);
        if AmpIdx > 0 then
          InboxProject := Copy(InboxProject, 1, AmpIdx - 1);
        if InboxProject <> '' then
        begin
          HandleAgentInboxGet(C, InboxProject);
          Exit;
        end;
      end;
      // GET /mcp?agent_ack=<id,id,...> — proxy confirms delivery
      var AckIdx := Pos('agent_ack=', LowerCase(QS));
      if AckIdx > 0 then
      begin
        var AckIds := Copy(QS, AckIdx + 10, Length(QS));
        var AmpIdx2 := Pos('&', AckIds);
        if AmpIdx2 > 0 then
          AckIds := Copy(AckIds, 1, AmpIdx2 - 1);
        if AckIds <> '' then
        begin
          HandleAgentAckGet(C, AckIds);
          Exit;
        end;
      end;

      C.Response.StatusCode := 405;
      C.Response.Close;
      Exit;
    end;

    // Only POST allowed for MCP
    if C.Request.MethodType <> THttpMethod.Post then
    begin
      C.Response.StatusCode := 405;
      C.Response.Close;
      Exit;
    end;

    // Auth: Bearer token or ?api_key= query parameter
    AuthHeader := '';
    C.Request.Headers.GetIfExists('Authorization', AuthHeader);
    if (AuthHeader = '') and FAllowUrlApiKey then
      AuthHeader := ExtractQueryApiKey(C.Request.Uri.Query);
    if AuthHeader = '' then
    begin
      SendAuthProblem(C, 401, AR_KEY_INVALID,
        'Missing credentials',
        'Bearer token or api_key parameter required.',
        'request_access');
      FLogger.Log(mlWarning, 'MCP auth failed: no Authorization header');
      Exit;
    end;

    AuthResult := ValidateRequestKey(FAuth, C, AuthHeader, TrustedProxies);
    if not AuthResult.Valid then
    begin
      // M3.11b forward-proof: pass AuthResult.AuthReason so future-
      // distinguished codes (key_revoked / key_expired) surface without
      // a second edit-pass. Today ValidateKey collapses all fails to
      // AR_KEY_INVALID — behaviour identical, just future-ready.
      SendAuthProblem(C, 403, AuthResult.AuthReason,
        'Invalid or expired API key',
        'The provided key is unknown, revoked, or expired beyond the 24h grace window.',
        'rotate');
      FLogger.Log(mlWarning, 'MCP auth failed: invalid key');
      Exit;
    end;

    // FR#2936/Plan#3266 M3.6b — capture request-context for forensic trio.
    // Consumed by mx_key_revoke (self-revoke) to populate revoke_ip +
    // revoke_user_agent. Same column sizes as admin path (VARCHAR 45/255).
    // X-Forwarded-For only from trusted proxies (BR#19105).
    AuthResult.RemoteIp := MxGetClientIp(C, TrustedProxies);
    if Length(AuthResult.RemoteIp) > 45 then
      AuthResult.RemoteIp := Copy(AuthResult.RemoteIp, 1, 45);
    C.Request.Headers.GetIfExists('User-Agent', AuthResult.UserAgent);
    if Length(AuthResult.UserAgent) > 255 then
      AuthResult.UserAgent := Copy(AuthResult.UserAgent, 1, 255);

    // Store auth for tool handlers (threadvar)
    MxSetThreadAuth(AuthResult);

    // M3.4b — publish remaining key lifetime to the client (secs)
    SetKeyExpiryHeader(C, AuthResult);

    // Read request body. Decoding and parsing are the only steps whose failure
    // is a parse error (JSON-RPC 2.0, 5.1): invalid UTF-8 raises here.
    ErrorCode := JSONRPC_PARSE_ERROR;
    ErrorText := 'Parse error';
    Body := TEncoding.UTF8.GetString(C.Request.Content);

    // Spec#4427 AC11 (Bug#4378): Sparkle Content-Length-header vs actual body
    // bytes diagnostic. Closes the OQ2 partial-read evidence gap left open by
    // Lesson#4198 — if the HTTP layer announced N bytes but Sparkle only
    // surfaced fewer to us, partial-read is confirmed and the [Bug4378.AC11]
    // log line will be the smoking gun. Cheap (one HEAD GetIfExists + one
    // conditional log line) so it can stay live indefinitely.
    var HdrContentLen: string := '';
    var HdrLenInt: Integer := -1;
    var ActualBytes: Integer := Length(C.Request.Content);
    C.Request.Headers.GetIfExists('Content-Length', HdrContentLen);
    if HdrContentLen <> '' then
      TryStrToInt(HdrContentLen, HdrLenInt);
    if (HdrLenInt > 0) and (ActualBytes < HdrLenInt) then
      FLogger.Log(mlWarning, Format(
        '[Bug4378.AC11] Sparkle body partial-read suspected: ' +
        'header_content_length=%d actual_bytes=%d delta=%d',
        [HdrLenInt, ActualBytes, HdrLenInt - ActualBytes]));

    if Body = '' then
    begin
      C.Response.StatusCode := 400;
      ResponseBytes := TEncoding.UTF8.GetBytes('{"error":"Empty request body"}');
      C.Response.Headers.SetValue('Content-Type', 'application/json');
      C.Response.Close(ResponseBytes);
      Exit;
    end;

    // Parse and process JSON-RPC request
    OwnedJson := nil;
    try
      Request := TMxMcpProtocol.ParseRequest(Body, OwnedJson);
      ErrorCode := JSONRPC_INTERNAL_ERROR;
      ErrorText := 'Internal error';

      // MCP-Protocol-Version: an unsupported value must be answered with 400.
      // A missing header is fine (proxies up to 1.0.11 do not send it). The body
      // is deliberately not a JSON-RPC error: clients of 2026-07-28 fall back to
      // initialize only when they find none of that revision's error codes.
      ProtocolHeader := '';
      C.Request.Headers.GetIfExists('MCP-Protocol-Version', ProtocolHeader);
      ProtocolHeader := Trim(ProtocolHeader);
      if (ProtocolHeader <> '') and (Request.Method <> 'initialize')
        and not TMxMcpProtocol.IsSupportedVersion(ProtocolHeader) then
      begin
        C.Response.StatusCode := 400;
        C.Response.Headers.SetValue('Content-Type', 'application/json');
        C.Response.Close(TEncoding.UTF8.GetBytes(
          '{"error":"Unsupported MCP-Protocol-Version"}'));
        Exit;
      end;

      ResponseJson := FProtocol.ProcessRequest(Request);
    finally
      OwnedJson.Free;
    end;

    // Notifications get no response
    if ResponseJson = '' then
    begin
      C.Response.StatusCode := 202;
      C.Response.Close;
      Exit;
    end;

    // Send JSON-RPC response
    C.Response.StatusCode := 200;
    C.Response.Headers.SetValue('Content-Type', 'application/json');
    ResponseBytes := TEncoding.UTF8.GetBytes(ResponseJson);
    C.Response.Close(ResponseBytes);

  except
    on E: Exception do
    begin
      // Scope-out from FR#3835: this 500 path emits a JSON-RPC 2.0 error
      // envelope (application/json), NOT RFC7807 problem+json. MCP transport
      // is JSON-RPC at the protocol layer, so clients expect the RPC error
      // shape here. Do NOT replace with SendInternalProblem in future sweeps.
      FLogger.Log(mlError, 'MCP request error: ' + E.Message);
      C.Response.StatusCode := 500;
      if E is EMxInvalidRequest then
      begin
        ErrorCode := JSONRPC_INVALID_REQUEST;
        ErrorText := 'Invalid Request';
      end;
      ResponseJson := TMxMcpProtocol.FormatError(nil, ErrorCode, ErrorText);
      ResponseBytes := TEncoding.UTF8.GetBytes(ResponseJson);
      C.Response.Headers.SetValue('Content-Type', 'application/json');
      C.Response.Close(ResponseBytes);
    end;
  end;
end;

// FR#19103 - GET /api/whoami. Read-only: device id and proxy version are not
// passed to ValidateKey, so no device binding is ever created. A key that
// already carries a device binding is accepted only when the X-Device-Id
// header (trimmed, max 64) equals the bound id; the comparison is done here,
// after ValidateKey. Missing or different id = 401. Every
// failure cause returns the same 401 body (no oracle). The key is never logged.
procedure TMxMcpApiModule.HandleWhoAmIGet(const C: THttpServerContext);
var
  AuthHeader, Host, Role, DeviceId: string;
  AuthResult: TMxAuthResult;
  Resp: TJSONObject;
  ResponseBytes: TBytes;
  RetryAfter: Integer;
  ClientIp: string;
begin
  // Client IP via trusted-proxy rule (BR#19105): behind a same-host proxy the
  // peer is the proxy for every client, so the raw peer would share one bucket.
  ClientIp := MxGetClientIp(C, TrustedProxies);

  // Per-IP failure limit (10 / 5 min): blocked before key validation.
  if FWhoAmIFailLimit.IsLimited(ClientIp, RetryAfter) then
  begin
    C.Response.StatusCode := 429;
    C.Response.Headers.SetValue('Content-Type', 'application/json');
    C.Response.Headers.SetValue('Retry-After', IntToStr(RetryAfter));
    C.Response.Close(TEncoding.UTF8.GetBytes('{"error":"too_many_requests"}'));
    FLogger.Log(mlWarning, 'whoami rate limited');
    Exit;
  end;

  AuthHeader := '';
  C.Request.Headers.GetIfExists('Authorization', AuthHeader);
  if (AuthHeader = '') and FAllowUrlApiKey then
    AuthHeader := ExtractQueryApiKey(C.Request.Uri.Query);

  AuthResult.Valid := False;
  if AuthHeader <> '' then
  begin
    Host := ClientIp;
    AuthResult := FAuth.ValidateKey(AuthHeader, '', '', Host, False);
  end;

  // Device id sent by the caller (same trim/64 limit as the MCP path). It is
  // only compared below, never handed to ValidateKey (that would bind).
  DeviceId := '';
  C.Request.Headers.GetIfExists('X-Device-Id', DeviceId);
  DeviceId := Copy(Trim(DeviceId), 1, 64);

  // Grace-window keys (expired < 24h) are refused (an expired key must not
  // mint new downstream sessions). Device-bound keys are refused unless the
  // supplied X-Device-Id equals the bound id.
  if not AuthResult.Valid or (AuthResult.AuthReason <> AR_OK)
    or ((AuthResult.BoundDeviceId <> '')
        and ((DeviceId = '')
             or not SameText(AuthResult.BoundDeviceId, DeviceId))) then
  begin
    FWhoAmIFailLimit.TryAcquire(ClientIp);  // record the failure
    C.Response.StatusCode := 401;
    C.Response.Headers.SetValue('Content-Type', 'application/json');
    C.Response.Headers.SetValue('WWW-Authenticate', 'Bearer realm="mxLore"');
    C.Response.Close(TEncoding.UTF8.GetBytes('{"error":"unauthorized"}'));
    FLogger.Log(mlWarning, 'whoami auth failed');
    Exit;
  end;

  if AuthResult.IsAdmin then
    Role := 'admin'
  else
    Role := 'developer';

  Resp := TJSONObject.Create;
  try
    Resp.AddPair('developer_id', TJSONNumber.Create(AuthResult.DeveloperId));
    Resp.AddPair('name', AuthResult.DeveloperName);
    Resp.AddPair('role', Role);
    ResponseBytes := TEncoding.UTF8.GetBytes(Resp.ToJSON);
  finally
    Resp.Free;
  end;
  SetKeyExpiryHeader(C, AuthResult);
  C.Response.StatusCode := 200;
  C.Response.Headers.SetValue('Content-Type', 'application/json');
  C.Response.Close(ResponseBytes);
end;

// GET ?agent_inbox=<project> — lightweight polling for proxy background thread
procedure TMxMcpApiModule.HandleAgentInboxGet(const C: THttpServerContext;
  const AProject: string);
var
  AuthHeader: string;
  AuthResult: TMxAuthResult;
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  ProjectId, I: Integer;
  Opts: TAgentInboxOptions;
  Rows: TArray<TAgentInboxRow>;
  Arr: TJSONArray;
  Row, Resp: TJSONObject;
  ResponseBytes: TBytes;
begin
  // Auth: Bearer token or ?api_key= query parameter
  AuthHeader := '';
  C.Request.Headers.GetIfExists('Authorization', AuthHeader);
  if (AuthHeader = '') and FAllowUrlApiKey then
    AuthHeader := ExtractQueryApiKey(C.Request.Uri.Query);
  if AuthHeader = '' then
  begin
    SendAuthProblem(C, 401, AR_KEY_INVALID,
      'Missing credentials',
      'Bearer token or api_key parameter required.',
      'request_access');
    Exit;
  end;

  AuthResult := ValidateRequestKey(FAuth, C, AuthHeader, TrustedProxies);
  if not AuthResult.Valid then
  begin
    SendAuthProblem(C, 403, AuthResult.AuthReason,
      'Invalid or expired API key',
      'The provided key is unknown, revoked, or expired beyond the 24h grace window.',
      'rotate');
    Exit;
  end;

  // M3.4b — publish remaining key lifetime (before Ctx acquisition so the
  // header is set even if the handler exits early on an error).
  SetKeyExpiryHeader(C, AuthResult);

  try
    Ctx := FPool.AcquireAuthContext(AuthResult, FLogger);
    if Ctx = nil then
    begin
      FLogger.Log(mlError,
        '[agent_inbox_get] AcquireAuthContext returned nil');
      SendInternalProblem(C, AR_AUTH_STATE_INVALID,
        'Context acquisition failed',
        'Failed to acquire an authenticated DB context. Retry; if it persists, rotate the API key and contact the project owner.');
      Exit;
    end;

    // Resolve project
    Qry := Ctx.CreateQuery(
      'SELECT id FROM projects WHERE slug = :slug AND is_active = TRUE');
    try
      Qry.ParamByName('slug').AsWideString :=AProject;
      Qry.Open;
      if Qry.IsEmpty then
      begin
        C.Response.StatusCode := 404;
        C.Response.Close;
        Exit;
      end;
      ProjectId := Qry.FieldByName('id').AsInteger;
    finally
      Qry.Free;
    end;

    // ACL: check read access
    if not Ctx.AccessControl.CheckProject(ProjectId, alReadOnly) then
    begin
      SendAuthProblem(C, 403, AR_PROJECT_NOT_ASSIGNED,
        'Insufficient project access',
        'Read access to the target project is required to list the agent inbox.',
        'request_access');
      Exit;
    end;

    // FR#3836: delegate fetch to Logic-layer. Archive-expired runs inside
    // FetchAgentInbox — fixes the pre-FR#3836 asymmetry where the REST path
    // left expired messages as 'pending' forever (CC2050 review).
    //
    // BR#13641: this path MUST apply the same filters as the mx_agent_inbox
    // tool. It previously passed identity 0 and both filters False, arguing
    // "the proxy poller has no dev identity". That was wrong: the poller
    // authenticates with a developer's API key — the very key CheckProject
    // above validates — so its identity is right here in Ctx. With the
    // filters off, the two read paths over agent_messages returned different
    // sets: the file buffer got every pending row of the project (including
    // the caller's OWN sent messages and rows addressed to another developer),
    // while the tool got the filtered subset. A file-watching consumer then
    // saw self-echo on every send and had to grep the raw buffer to
    // compensate — a client working around a server defect. Identity comes
    // from the same accessors the tool path uses, so both stay in lockstep.
    Opts.ProjectId := ProjectId;
    Opts.MyDeveloperId := Ctx.AccessControl.GetDeveloperId;
    Opts.MyClientKeyId := Ctx.AccessControl.GetClientKeyId;
    Opts.LimitCount := 20;
    Opts.FilterTargetDeveloper := True;  // Spec #1964 broadcast/direct filter
    Opts.FilterSelfEcho := True;         // Build 105 intra-project self-talk guard
    // sql/052 (BR#13641) receiver-instance filter. ⚡ Gated on a real key identity:
    // with KeyId = 0 the clause would degenerate to `= 0` and hide every targeted
    // message from a poller that simply has no key.
    Opts.FilterTargetClientKey := Opts.MyClientKeyId > 0;
    Rows := FetchAgentInbox(Ctx, Opts);

    // Compact REST response shape: {id, type, payload, from, priority, ref}
    Arr := TJSONArray.Create;
    try
      for I := Low(Rows) to High(Rows) do
      begin
        Row := TJSONObject.Create;
        try
          Row.AddPair('id', TJSONNumber.Create(Rows[I].Id));
          Row.AddPair('type', Rows[I].MessageType);
          Row.AddPair('payload', Rows[I].Payload);
          Row.AddPair('from', Rows[I].SenderProject);
          Row.AddPair('priority', Rows[I].Priority);
          if Rows[I].HasRefDocId then
            Row.AddPair('ref', TJSONNumber.Create(Rows[I].RefDocId));
          Arr.Add(Row);
          Row := nil; // ownership transferred to Arr
        except
          Row.Free;
          raise;
        end;
      end;
    except
      Arr.Free;
      raise;
    end;

    // Note: messages stay 'pending' until proxy confirms delivery via
    // GET ?agent_ack=<id,id,...> — prevents data loss if proxy crashes

    Resp := TJSONObject.Create;
    try
      Resp.AddPair('count', TJSONNumber.Create(Arr.Count));
      Resp.AddPair('messages', Arr);
      Arr := nil; // ownership transferred to Resp
      C.Response.StatusCode := 200;
      C.Response.Headers.SetValue('Content-Type', 'application/json');
      ResponseBytes := TEncoding.UTF8.GetBytes(Resp.ToJSON);
      C.Response.Close(ResponseBytes);
    finally
      Arr.Free; // no-op if nil (ownership transferred)
      Resp.Free;
    end;
  except
    on E: Exception do
    begin
      FLogger.Log(mlError,
        '[agent_inbox_get] ' + E.ClassName + ': ' + E.Message);
      try
        SendInternalProblem(C, AR_SERVER_ERROR,
          'Internal server error',
          'An unexpected error occurred while fetching the agent inbox. Retry; the server log carries the exception class and message for diagnosis.');
      except
        on E2: Exception do
          FLogger.Log(mlWarning,
            '[agent_inbox_get] response close after error failed: ' +
            E2.ClassName + ': ' + E2.Message);
      end;
    end;
  end;
end;

// GET ?agent_ack=<id,id,...> — proxy confirms delivery, mark as read
procedure TMxMcpApiModule.HandleAgentAckGet(const C: THttpServerContext;
  const AIds: string);
var
  AuthHeader: string;
  AuthResult: TMxAuthResult;
  Ctx: IMxDbContext;
  Ids: TArray<Integer>;
  AckOpts: TAgentAckOptions;
  IdCount, IdVal: Integer;
  ResponseBytes: TBytes;
begin
  AuthHeader := '';
  C.Request.Headers.GetIfExists('Authorization', AuthHeader);
  if (AuthHeader = '') and FAllowUrlApiKey then
    AuthHeader := ExtractQueryApiKey(C.Request.Uri.Query);
  if AuthHeader = '' then
  begin
    SendAuthProblem(C, 401, AR_KEY_INVALID,
      'Missing credentials',
      'Bearer token or api_key parameter required.',
      'request_access');
    Exit;
  end;

  AuthResult := ValidateRequestKey(FAuth, C, AuthHeader, TrustedProxies);
  if not AuthResult.Valid then
  begin
    SendAuthProblem(C, 403, AuthResult.AuthReason,
      'Invalid or expired API key',
      'The provided key is unknown, revoked, or expired beyond the 24h grace window.',
      'rotate');
    Exit;
  end;

  // M3.4b — publish remaining key lifetime
  SetKeyExpiryHeader(C, AuthResult);

  try
    Ctx := FPool.AcquireAuthContext(AuthResult, FLogger);
    if Ctx = nil then
    begin
      FLogger.Log(mlError,
        '[agent_ack_get] AcquireAuthContext returned nil');
      SendInternalProblem(C, AR_AUTH_STATE_INVALID,
        'Context acquisition failed',
        'Failed to acquire an authenticated DB context. Retry; if it persists, rotate the API key and contact the project owner.');
      Exit;
    end;

    // Validate: only allow positive integers (prevent SQL injection via
    // explicit parse + type-check before the Logic-layer handles the list).
    var Parts := AIds.Split([',']);
    SetLength(Ids, Length(Parts));
    IdCount := 0;
    for var Part in Parts do
    begin
      IdVal := StrToIntDef(Trim(Part), -1);
      if IdVal > 0 then
      begin
        Ids[IdCount] := IdVal;
        Inc(IdCount);
      end;
    end;
    SetLength(Ids, IdCount);
    if IdCount = 0 then
    begin
      C.Response.StatusCode := 400;
      C.Response.Close;
      Exit;
    end;

    // FR#3836/FR#3860: delegate to Logic-layer. REST path does NOT enforce
    // project-ownership (proxy polls one project per session; target_project_id
    // filter skipped). Preserves pre-FR#3836 semantics exactly. EnforceOwnership
    // replaces the former ProjectId=0 sentinel convention.
    AckOpts.EnforceOwnership := False;
    AckOpts.ProjectId := 0; // unused when EnforceOwnership=false
    AckOpts.NewStatus := 'read';
    // BR#13641 / sql/052: the proxy acks automatically once its buffer file is
    // gone. Without this restriction that blind ack could quit a message
    // addressed to a DIFFERENT instance, which then never received it — the ack
    // trap reached through the REST path. A caller may only ack what the same
    // key was allowed to read; broadcasts (NULL target key) stay ackable.
    // ⚡ Gated on a real key identity — see the inbox path for why `= 0` must
    // never become the filter value.
    AckOpts.MyClientKeyId := Ctx.AccessControl.GetClientKeyId;
    AckOpts.RestrictToMyClientKey := AckOpts.MyClientKeyId > 0;
    AckAgentMessages(Ctx, Ids, AckOpts);

    C.Response.StatusCode := 200;
    ResponseBytes := TEncoding.UTF8.GetBytes('{"ok":true}');
    C.Response.Headers.SetValue('Content-Type', 'application/json');
    C.Response.Close(ResponseBytes);
  except
    on E: Exception do
    begin
      FLogger.Log(mlError,
        '[agent_ack_get] ' + E.ClassName + ': ' + E.Message);
      try
        SendInternalProblem(C, AR_SERVER_ERROR,
          'Internal server error',
          'An unexpected error occurred while acknowledging agent messages. Retry; the server log carries the exception class and message for diagnosis.');
      except
        on E2: Exception do
          FLogger.Log(mlWarning,
            '[agent_ack_get] response close after error failed: ' +
            E2.ClassName + ': ' + E2.Message);
      end;
    end;
  end;
end;

{ TMxMcpServer }

constructor TMxMcpServer.Create(APool: TMxConnectionPool;
  AAuth: TMxAuthManager; ARegistry: TMxMcpRegistry;
  AConfig: TMxConfig; ALogger: IMxLogger);
var
  BaseUrl: string;
begin
  inherited Create;
  FPool := APool;
  FLogger := ALogger;
  FPort := AConfig.ServerPort;
  FBindAddress := AConfig.BindAddress;

  BaseUrl := mxListenerPrefix(FBindAddress, FPort);

  FSettings := TMxSettingsCache.Create(APool);
  FServer := THttpSysServer.Create;
  // Register the configured host instead of Sparkle's default '+'. A specific
  // host needs its own urlacl and no 'http://+:port/' reservation (else 503).
  FServer.KeepHostInUrlPrefixes := True;
  var Module := TMxMcpApiModule.Create(BaseUrl, APool, AAuth, ARegistry, ALogger,
    AConfig.AllowUrlApiKey, FSettings);
  Module.AddMiddleware(TCorsMiddleware.Create('*', 'POST'));
  FServer.AddModule(Module);

  FLogger.Log(mlDebug, 'MCP server configured on port ' + IntToStr(FPort));
end;

destructor TMxMcpServer.Destroy;
begin
  Stop;
  FreeAndNil(FServer);
  FreeAndNil(FSettings);
  inherited;
end;

procedure TMxMcpServer.Start;
var
  BaseUrl: string;
begin
  FServer.Start;
  // Upgrade safety: an old 'http://+:port/' reservation makes the host-bound
  // listener answer 503. Fall back to all interfaces instead of going dark.
  BaseUrl := mxListenerPrefix(FBindAddress, FPort);
  if (Pos('+', BaseUrl) = 0) and mxListenerAnswers503(BaseUrl) then
  begin
    FServer.Stop;
    FServer.KeepHostInUrlPrefixes := False;
    FServer.Start;
    FLogger.Log(mlError, 'MCP listener ' + BaseUrl + ' answered 503 (http://+:' +
      IntToStr(FPort) + '/ reservation present). FALLBACK: listening on ALL interfaces. Fix: ' +
      'netsh http delete urlacl url=http://+:' + IntToStr(FPort) + '/ && ' +
      'netsh http add urlacl url=' + BaseUrl + ' sddl=D:(A;;GX;;;WD), then restart');
  end;
  FLogger.Log(mlInfo, 'MCP server started on port ' + IntToStr(FPort));
end;

procedure TMxMcpServer.Stop;
begin
  if Assigned(FServer) then
  begin
    FServer.Stop;
    FLogger.Log(mlInfo, 'MCP server stopped');
  end;
end;

end.
