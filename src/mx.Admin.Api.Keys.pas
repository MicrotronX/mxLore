unit mx.Admin.Api.Keys;

interface

uses
  Sparkle.HttpServer.Context,
  mx.Types, mx.Data.Pool;

procedure HandleGetKeys(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
procedure HandleCreateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
procedure HandleDeleteKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer; AHardDelete: Boolean;
  ALogger: IMxLogger);
procedure HandleUpdateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer; ALogger: IMxLogger);
// FR#2936/Plan#3266 M3.6 — POST /api/keys/{id}/revoke (admin-UI is admin-only
// by login gate so all sessions here are admin; "self-revoke" via MCP is a
// separate future endpoint). Body (optional): {"reason": "<short rationale>"}.
// Sets revoked_at + revoked_by (acting dev) + revoked_reason + forensik trio
// (revoke_ip, revoke_user_agent, revoke_actor_type ['admin'|'self']) and
// flips is_active=FALSE. Permanent (NIST SP 800-63D) — no un-revoke endpoint.
procedure HandleRevokeKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer;
  AActorDevId: Integer; const ATrustedProxies: string; ALogger: IMxLogger);
// FR#2936/Plan#3266 M3.5 — POST /api/keys/{id}/rotate. Atomic rotate-in-tx:
// revokes old + creates new (same dev, name, permissions, fresh expires_at
// per role-default). One-time plaintext key returned.
procedure HandleRotateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer;
  AActorDevId: Integer; const ATrustedProxies: string; ALogger: IMxLogger);
procedure HandleGetEnvironments(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
procedure HandleDeleteEnvironment(const C: THttpServerContext;
  APool: TMxConnectionPool; AEnvId: Integer; ALogger: IMxLogger);

implementation

uses
  System.SysUtils, System.DateUtils, System.JSON, System.Hash, Data.DB,
  FireDAC.Comp.Client,
  mx.Admin.Server, mx.Crypto, mx.Net.ClientIp;

procedure HandleGetKeys(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Arr: TJSONArray;
  Obj, Json: TJSONObject;
begin
  Ctx := APool.AcquireContext;
  Qry := Ctx.CreateQuery(
    'SELECT id, name, key_prefix, permissions, is_active, created_at, expires_at, ' +
    'last_used_at, last_used_ip, key_kind, device_id, bound_at, bound_host, ' +
    'last_seen_proxy_version, revoked_at, revoke_actor_type ' +
    'FROM client_keys WHERE developer_id = :dev_id ORDER BY COALESCE(last_used_at, ''1970-01-01'') DESC, created_at DESC');
  try
    Qry.ParamByName('dev_id').AsInteger := ADevId;
    Qry.Open;

    Arr := TJSONArray.Create;
    while not Qry.Eof do
    begin
      Obj := TJSONObject.Create;
      Obj.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
      Obj.AddPair('name', Qry.FieldByName('name').AsString);
      if not Qry.FieldByName('key_prefix').IsNull then
        Obj.AddPair('key_prefix', Qry.FieldByName('key_prefix').AsString);
      Obj.AddPair('permissions', Qry.FieldByName('permissions').AsString);
      Obj.AddPair('is_active', TJSONBool.Create(Qry.FieldByName('is_active').AsBoolean));
      if not Qry.FieldByName('revoked_at').IsNull then
        Obj.AddPair('revoked_at', MxDateStr(Qry.FieldByName('revoked_at')));
      if not Qry.FieldByName('revoke_actor_type').IsNull then
        Obj.AddPair('revoke_actor_type', Qry.FieldByName('revoke_actor_type').AsString);
      Obj.AddPair('created_at', MxDateStr(Qry.FieldByName('created_at')));
      if not Qry.FieldByName('expires_at').IsNull then
        Obj.AddPair('expires_at', MxDateStr(Qry.FieldByName('expires_at')))
      else
        Obj.AddPair('expires_at', TJSONNull.Create);
      if not Qry.FieldByName('last_used_at').IsNull then
        Obj.AddPair('last_used_at', MxDateStr(Qry.FieldByName('last_used_at')))
      else
        Obj.AddPair('last_used_at', TJSONNull.Create);
      if not Qry.FieldByName('last_used_ip').IsNull then
        Obj.AddPair('last_used_ip', Qry.FieldByName('last_used_ip').AsString)
      else
        Obj.AddPair('last_used_ip', TJSONNull.Create);
      // Spec#17110: binding state (sql/053)
      Obj.AddPair('key_kind', Qry.FieldByName('key_kind').AsString);
      Obj.AddPair('is_bound', TJSONBool.Create(not Qry.FieldByName('device_id').IsNull));
      if not Qry.FieldByName('bound_at').IsNull then
        Obj.AddPair('bound_at', MxDateStr(Qry.FieldByName('bound_at')))
      else
        Obj.AddPair('bound_at', TJSONNull.Create);
      if not Qry.FieldByName('bound_host').IsNull then
        Obj.AddPair('bound_host', Qry.FieldByName('bound_host').AsString)
      else
        Obj.AddPair('bound_host', TJSONNull.Create);
      if not Qry.FieldByName('last_seen_proxy_version').IsNull then
        Obj.AddPair('last_seen_proxy_version', Qry.FieldByName('last_seen_proxy_version').AsString)
      else
        Obj.AddPair('last_seen_proxy_version', TJSONNull.Create);
      Arr.AddElement(Obj);
      Qry.Next;
    end;

    Json := TJSONObject.Create;
    try
      Json.AddPair('keys', Arr);
      MxSendJson(C, 200, Json);
    finally
      Json.Free;
    end;
  finally
    Qry.Free;
  end;
end;

procedure HandleCreateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
var
  Body, Json: TJSONObject;
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Name, Permissions, ExpiresAt: string;
  RawKey, KeyHash, GuidStr: string;
  G: TGUID;
  NewId: Integer;
begin
  Body := MxParseBody(C);
  if Body = nil then
  begin
    MxSendError(C, 400, 'invalid_body');
    Exit;
  end;

  try
    Name := Body.GetValue<string>('name', '');
    Permissions := Body.GetValue<string>('permissions', 'read');
    ExpiresAt := Body.GetValue<string>('expires_at', '');
    // Spec#17110 Req 3: 'cloud' only by explicit admin choice; 'device' never by hand
    var KeyKind: string := LowerCase(Body.GetValue<string>('key_kind', 'unbound'));
    if KeyKind <> 'cloud' then
      KeyKind := 'unbound';

    if Name = '' then
    begin
      MxSendError(C, 400, 'missing_name');
      Exit;
    end;

    // Whitelist permissions (must match DB ENUM: read, readwrite, admin)
    if not SameText(Permissions, 'read') and
       not SameText(Permissions, 'readwrite') and
       not SameText(Permissions, 'admin') then
      Permissions := 'read';

    // Generate key: mxk_ + 32 hex chars from GUID
    CreateGUID(G);
    GuidStr := GUIDToString(G);
    GuidStr := StringReplace(GuidStr, '{', '', [rfReplaceAll]);
    GuidStr := StringReplace(GuidStr, '}', '', [rfReplaceAll]);
    GuidStr := StringReplace(GuidStr, '-', '', [rfReplaceAll]);
    RawKey := 'mxk_' + LowerCase(GuidStr);

    // PBKDF2-HMAC-SHA256 hash for storage
    KeyHash := MxHashKey(RawKey);

    Ctx := APool.AcquireContext;
    Qry := Ctx.CreateQuery(
      'INSERT INTO client_keys (developer_id, name, key_hash, key_prefix, permissions, expires_at, key_kind) ' +
      'VALUES (:dev_id, :name, :hash, :prefix, :perms, :expires, :kind)');
    try
      Qry.ParamByName('dev_id').AsInteger := ADevId;
      Qry.ParamByName('kind').AsWideString := KeyKind;
      Qry.ParamByName('name').AsWideString :=Name;
      Qry.ParamByName('hash').AsWideString :=KeyHash;
      Qry.ParamByName('prefix').AsWideString :=Copy(RawKey, 1, 12);
      Qry.ParamByName('perms').AsWideString :=Permissions;
      // M3.3 role-dependent default expiry. INI overrides not yet plumbed —
      // hard-coded defaults per Plan#3266: admin=180d, readwrite=90d, read=30d.
      // Caller may override via explicit expires_at in body. Empty -> default.
      if ExpiresAt <> '' then
        Qry.ParamByName('expires').AsWideString :=ExpiresAt
      else
      begin
        var DefaultDays: Integer := 30;
        if SameText(Permissions, 'admin') then DefaultDays := 180
        else if SameText(Permissions, 'readwrite') then DefaultDays := 90;
        Qry.ParamByName('expires').AsDateTime := IncDay(Now, DefaultDays);
      end;
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    Qry := Ctx.CreateQuery('SELECT LAST_INSERT_ID() AS id');
    try
      Qry.Open;
      NewId := Qry.FieldByName('id').AsInteger;
    finally
      Qry.Free;
    end;

    ALogger.Log(mlInfo, 'Key created: ' + Name + ' for dev ' + IntToStr(ADevId));

    // Return plaintext key (shown ONCE only)
    Json := TJSONObject.Create;
    try
      Json.AddPair('id', TJSONNumber.Create(NewId));
      Json.AddPair('key', RawKey);
      Json.AddPair('name', Name);
      MxSendJson(C, 201, Json);
    finally
      Json.Free;
    end;
  finally
    Body.Free;
  end;
end;

procedure HandleDeleteKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer; AHardDelete: Boolean;
  ALogger: IMxLogger);
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Json: TJSONObject;
begin
  Ctx := APool.AcquireContext;

  if AHardDelete then
  begin
    // Kaskadierend: Environments loeschen die an Keys dieses IDs haengen
    Qry := Ctx.CreateQuery(
      'DELETE FROM developer_environments WHERE client_key_id = :id');
    try
      Qry.ParamByName('id').AsInteger := AKeyId;
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    Qry := Ctx.CreateQuery('DELETE FROM client_keys WHERE id = :id');
  end
  else
    Qry := Ctx.CreateQuery(
      'UPDATE client_keys SET is_active = FALSE WHERE id = :id');

  try
    Qry.ParamByName('id').AsInteger := AKeyId;
    Qry.ExecSQL;

    if Qry.RowsAffected = 0 then
    begin
      MxSendError(C, 404, 'key_not_found');
      Exit;
    end;
  finally
    Qry.Free;
  end;

  if AHardDelete then
    ALogger.Log(mlInfo, 'Key hard-deleted: ID ' + IntToStr(AKeyId))
  else
    ALogger.Log(mlInfo, 'Key deactivated: ID ' + IntToStr(AKeyId));

  Json := TJSONObject.Create;
  try
    Json.AddPair('ok', TJSONBool.Create(True));
    MxSendJson(C, 200, Json);
  finally
    Json.Free;
  end;
end;

procedure HandleUpdateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer; ALogger: IMxLogger);
var
  Body, Json: TJSONObject;
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Permissions: string;
begin
  Body := MxParseBody(C);
  if Body = nil then
  begin
    MxSendError(C, 400, 'invalid_body');
    Exit;
  end;

  try
    // Spec#17110 Req 3/6/12: PUT /keys/:id {key_kind} — admin sets 'cloud'
    // (exempt from binding) or 'unbound' (also clears the device binding, so
    // the next request re-binds). 'device' is never set by hand: only the
    // atomic first-bind in mx.Auth.pas produces it.
    var KeyKind: string := Body.GetValue<string>('key_kind', '');
    if KeyKind <> '' then
    begin
      if not SameText(KeyKind, 'cloud') and not SameText(KeyKind, 'unbound') then
      begin
        MxSendError(C, 400, 'invalid_key_kind');
        Exit;
      end;
      KeyKind := LowerCase(KeyKind);
      Ctx := APool.AcquireContext;
      // Existence check separate: MariaDB RowsAffected counts CHANGED rows,
      // so re-setting the same kind would otherwise report 404.
      Qry := Ctx.CreateQuery('SELECT id FROM client_keys WHERE id = :id');
      try
        Qry.ParamByName('id').AsInteger := AKeyId;
        Qry.Open;
        if Qry.IsEmpty then
        begin
          MxSendError(C, 404, 'key_not_found');
          Exit;
        end;
      finally
        Qry.Free;
      end;
      Qry := Ctx.CreateQuery(
        'UPDATE client_keys SET key_kind = :kind, device_id = NULL, ' +
        '  bound_at = NULL, bound_host = NULL ' +
        'WHERE id = :id');
      try
        Qry.ParamByName('kind').AsWideString := KeyKind;
        Qry.ParamByName('id').AsInteger := AKeyId;
        Qry.ExecSQL;
      finally
        Qry.Free;
      end;
      ALogger.Log(mlInfo, 'Key kind changed: ID ' + IntToStr(AKeyId) +
        ' -> ' + KeyKind + ' (device binding cleared)');
      Json := TJSONObject.Create;
      try
        Json.AddPair('ok', TJSONBool.Create(True));
        MxSendJson(C, 200, Json);
      finally
        Json.Free;
      end;
      Exit;
    end;

    // FR#24526: PUT /keys/:id {extend:true} renews for the role default period
    // (current permissions), {expires_at:'YYYY-MM-DD'} sets an explicit end
    // date (23:59:59, must be in the future). Never clears the expiry.
    var ExtendV: TJSONValue := Body.GetValue('extend');
    var ExtendDate: string := '';
    if Body.GetValue('expires_at') <> nil then
      ExtendDate := Trim(Body.GetValue<string>('expires_at', ''));
    if ((ExtendV <> nil) and (ExtendV is TJSONTrue)) or (ExtendDate <> '') then
    begin
      var NewExp: TDateTime := 0;
      var ExtDays: Integer := 30;
      var CurExp: TDateTime := 0;
      var ExtPerms: string;
      if ExtendDate <> '' then
      begin
        var Y, M, D: Integer;
        var Ok: Boolean := (Length(ExtendDate) = 10) and (ExtendDate[5] = '-') and
          (ExtendDate[8] = '-');
        for var I := 1 to Length(ExtendDate) do
          if (I <> 5) and (I <> 8) and not CharInSet(ExtendDate[I], ['0'..'9']) then
            Ok := False;
        Ok := Ok and
          TryStrToInt(Copy(ExtendDate, 1, 4), Y) and
          TryStrToInt(Copy(ExtendDate, 6, 2), M) and
          TryStrToInt(Copy(ExtendDate, 9, 2), D);
        if Ok then
          Ok := (Y >= 2000) and (Y <= 2100) and
            TryEncodeDateTime(Y, M, D, 23, 59, 59, 0, NewExp);
        if Ok and (NewExp <= Now) then Ok := False;
        if not Ok then
        begin
          MxSendError(C, 400, 'invalid_expires_at');
          Exit;
        end;
      end;
      Ctx := APool.AcquireContext;
      // Existence check separate (RowsAffected counts changed rows only).
      Qry := Ctx.CreateQuery(
        'SELECT permissions, expires_at FROM client_keys ' +
        'WHERE id = :id AND is_active = TRUE AND revoked_at IS NULL');
      try
        Qry.ParamByName('id').AsInteger := AKeyId;
        Qry.Open;
        if Qry.IsEmpty then
        begin
          MxSendError(C, 404, 'key_not_found');
          Exit;
        end;
        ExtPerms := Qry.FieldByName('permissions').AsString;
        // Role-default renewal never shortens a later expiry and never turns
        // a key without expiry into an expiring one.
        if ExtendDate = '' then
        begin
          if Qry.FieldByName('expires_at').IsNull then
          begin
            MxSendError(C, 409, 'no_expiry');
            Exit;
          end;
          CurExp := Qry.FieldByName('expires_at').AsDateTime;
        end;
      finally
        Qry.Free;
      end;
      if SameText(ExtPerms, 'admin') then ExtDays := 180
      else if SameText(ExtPerms, 'readwrite') then ExtDays := 90;
      if ExtendDate = '' then
      begin
        NewExp := Now + ExtDays;
        if CurExp > NewExp then
          NewExp := CurExp;
      end;
      // Renewal reset: clear last_warned_stage so the next cycle warns again.
      Qry := Ctx.CreateQuery(
        'UPDATE client_keys SET expires_at = :exp, last_warned_stage = NULL ' +
        'WHERE id = :id AND is_active = TRUE AND revoked_at IS NULL');
      try
        Qry.ParamByName('exp').AsDateTime := NewExp;
        Qry.ParamByName('id').AsInteger := AKeyId;
        Qry.ExecSQL;
      finally
        Qry.Free;
      end;
      ALogger.Log(mlInfo, 'Key expiry extended: ID ' + IntToStr(AKeyId) +
        ' -> ' + FormatDateTime('yyyy-mm-dd hh:nn', NewExp));
      Json := TJSONObject.Create;
      try
        Json.AddPair('ok', TJSONBool.Create(True));
        Json.AddPair('expires_at', FormatDateTime('dd.mm.yyyy hh:nn', NewExp));
        MxSendJson(C, 200, Json);
      finally
        Json.Free;
      end;
      Exit;
    end;

    Permissions := Body.GetValue<string>('permissions', '');
    if (Permissions = '') or
       (not SameText(Permissions, 'read') and
        not SameText(Permissions, 'readwrite') and
        not SameText(Permissions, 'admin')) then
    begin
      MxSendError(C, 400, 'invalid_permissions');
      Exit;
    end;

    // Bug#3351: role change must re-align expires_at per M3.3 role-defaults,
    // otherwise admin->read keeps the 180d window (policy drift).
    var RoleDays: Integer := 30;
    if SameText(Permissions, 'admin') then RoleDays := 180
    else if SameText(Permissions, 'readwrite') then RoleDays := 90;

    Ctx := APool.AcquireContext;
    // FR#3504-#1 Renewal-Reset: extending expires_at pushes the key back out
    // of the 14d cadence window — last_warned_stage must be cleared so the
    // next cycle gets full 14d/7d/3d/24h/1h warnings instead of being
    // silently suppressed by a stale '1h' stamp from the prior cycle.
    Qry := Ctx.CreateQuery(
      'UPDATE client_keys SET permissions = :perms, ' +
      '  expires_at = DATE_ADD(NOW(), INTERVAL :days DAY), ' +
      '  last_warned_stage = NULL ' +
      'WHERE id = :id');
    try
      Qry.ParamByName('perms').AsWideString :=Permissions;
      Qry.ParamByName('days').AsInteger := RoleDays;
      Qry.ParamByName('id').AsInteger := AKeyId;
      Qry.ExecSQL;

      if Qry.RowsAffected = 0 then
      begin
        MxSendError(C, 404, 'key_not_found');
        Exit;
      end;
    finally
      Qry.Free;
    end;

    ALogger.Log(mlInfo, 'Key role changed: ID ' + IntToStr(AKeyId) +
      ' -> ' + Permissions + ' (expiry realigned to ' +
      IntToStr(RoleDays) + 'd)');

    Json := TJSONObject.Create;
    try
      Json.AddPair('ok', TJSONBool.Create(True));
      MxSendJson(C, 200, Json);
    finally
      Json.Free;
    end;
  finally
    Body.Free;
  end;
end;

procedure HandleGetEnvironments(const C: THttpServerContext;
  APool: TMxConnectionPool; ADevId: Integer; ALogger: IMxLogger);
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Arr: TJSONArray;
  Obj, Json: TJSONObject;
begin
  Ctx := APool.AcquireContext;
  Qry := Ctx.CreateQuery(
    'SELECT de.id, de.env_key, de.env_value, ' +
    '  ck.name AS key_name, ' +
    '  COALESCE(p.slug, ''_global'') AS project_slug ' +
    'FROM developer_environments de ' +
    'JOIN client_keys ck ON ck.id = de.client_key_id ' +
    'LEFT JOIN projects p ON p.id = de.project_id ' +
    'WHERE ck.developer_id = :dev_id ' +
    'ORDER BY de.env_key, project_slug');
  try
    Qry.ParamByName('dev_id').AsInteger := ADevId;
    Qry.Open;

    Arr := TJSONArray.Create;
    while not Qry.Eof do
    begin
      Obj := TJSONObject.Create;
      Obj.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
      Obj.AddPair('env_key', Qry.FieldByName('env_key').AsString);
      Obj.AddPair('env_value', Qry.FieldByName('env_value').AsString);
      Obj.AddPair('key_name', Qry.FieldByName('key_name').AsString);
      Obj.AddPair('project', Qry.FieldByName('project_slug').AsString);
      Arr.AddElement(Obj);
      Qry.Next;
    end;

    Json := TJSONObject.Create;
    try
      Json.AddPair('environments', Arr);
      MxSendJson(C, 200, Json);
    finally
      Json.Free;
    end;
  finally
    Qry.Free;
  end;
end;

procedure HandleDeleteEnvironment(const C: THttpServerContext;
  APool: TMxConnectionPool; AEnvId: Integer; ALogger: IMxLogger);
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Json: TJSONObject;
begin
  Ctx := APool.AcquireContext;
  Qry := Ctx.CreateQuery(
    'DELETE FROM developer_environments WHERE id = :id');
  try
    Qry.ParamByName('id').AsInteger := AEnvId;
    Qry.ExecSQL;

    if Qry.RowsAffected = 0 then
    begin
      MxSendError(C, 404, 'env_not_found');
      Exit;
    end;
  finally
    Qry.Free;
  end;

  ALogger.Log(mlInfo, 'Environment deleted: ID ' + IntToStr(AEnvId));

  Json := TJSONObject.Create;
  try
    Json.AddPair('ok', TJSONBool.Create(True));
    MxSendJson(C, 200, Json);
  finally
    Json.Free;
  end;
end;

// FR#2936/Plan#3266 M3.5 — atomic key rotation. Single DB transaction:
// revoke old + create new, same developer/name/permissions, fresh expires_at
// per role-default. All-or-nothing → no orphan state → no boot reconcile
// pass needed (Plan M3.5 RotationOrphansReconcile intentionally omitted).
procedure HandleRotateKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer;
  AActorDevId: Integer; const ATrustedProxies: string; ALogger: IMxLogger);
var
  Json: TJSONObject;
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  OwnerDevId, NewKeyId, DefaultDays: Integer;
  OldName, OldPermissions: string;
  NewRawKey, NewKeyHash, GuidStr, ClientIP, UserAgent: string;
  G: TGUID;
  InTx: Boolean;
  NewExpires: TDateTime;
begin
  if AActorDevId <= 0 then
  begin
    MxSendError(C, 401, 'no_session');
    Exit;
  end;

  Ctx := APool.AcquireContext;

  // Pre-check: key exists, not already revoked → capture name/permissions
  Qry := Ctx.CreateQuery(
    'SELECT developer_id, name, permissions, revoked_at ' +
    'FROM client_keys WHERE id = :id');
  try
    Qry.ParamByName('id').AsInteger := AKeyId;
    Qry.Open;
    if Qry.IsEmpty then
    begin
      MxSendError(C, 404, 'key_not_found');
      Exit;
    end;
    if not Qry.FieldByName('revoked_at').IsNull then
    begin
      MxSendError(C, 409, 'already_revoked');
      Exit;
    end;
    OwnerDevId     := Qry.FieldByName('developer_id').AsInteger;
    OldName        := Qry.FieldByName('name').AsString;
    OldPermissions := Qry.FieldByName('permissions').AsString;
  finally
    Qry.Free;
  end;

  CreateGUID(G);
  GuidStr := StringReplace(GUIDToString(G), '{', '', [rfReplaceAll]);
  GuidStr := StringReplace(GuidStr, '}', '', [rfReplaceAll]);
  GuidStr := StringReplace(GuidStr, '-', '', [rfReplaceAll]);
  NewRawKey  := 'mxk_' + LowerCase(GuidStr);
  NewKeyHash := MxHashKey(NewRawKey);

  DefaultDays := 30;
  if SameText(OldPermissions, 'admin') then DefaultDays := 180
  else if SameText(OldPermissions, 'readwrite') then DefaultDays := 90;

  ClientIP := MxGetClientIp(C, ATrustedProxies);  // BR#19105: trusted-proxy rule
  UserAgent := '';
  C.Request.Headers.GetIfExists('User-Agent', UserAgent);
  if Length(ClientIP) > 45 then ClientIP := Copy(ClientIP, 1, 45);
  if Length(UserAgent) > 255 then UserAgent := Copy(UserAgent, 1, 255);

  InTx := False;
  try
    Ctx.StartTransaction;
    InTx := True;

    Qry := Ctx.CreateQuery(
      'UPDATE client_keys SET ' +
      '  revoked_at = NOW(), revoked_by = :actor, revoked_reason = :reason, ' +
      '  revoke_ip = :ip, revoke_user_agent = :ua, ' +
      '  revoke_actor_type = ''rotation'', is_active = FALSE ' +
      'WHERE id = :id AND revoked_at IS NULL');
    try
      Qry.ParamByName('actor').AsInteger := AActorDevId;
      Qry.ParamByName('reason').AsWideString := 'rotation';
      if ClientIP <> '' then
        Qry.ParamByName('ip').AsWideString := ClientIP
      else
      begin
        Qry.ParamByName('ip').DataType := ftString;
        Qry.ParamByName('ip').Clear;
      end;
      if UserAgent <> '' then
        Qry.ParamByName('ua').AsWideString := UserAgent
      else
      begin
        Qry.ParamByName('ua').DataType := ftString;
        Qry.ParamByName('ua').Clear;
      end;
      Qry.ParamByName('id').AsInteger := AKeyId;
      Qry.ExecSQL;
      if Qry.RowsAffected = 0 then
      begin
        Ctx.Rollback;
        InTx := False;
        MxSendError(C, 409, 'already_revoked');
        Exit;
      end;
    finally
      Qry.Free;
    end;

    // Spec#17110: rotation replaces the secret, not the device — carry
    // key_kind + binding over from the (now revoked) old row. Re-binding
    // would open a first-use window and turn a cloud key into unbound.
    Qry := Ctx.CreateQuery(
      'INSERT INTO client_keys ' +
      '(developer_id, name, key_hash, key_prefix, permissions, expires_at, ' +
      ' key_kind, device_id, bound_at, bound_host) ' +
      'SELECT :dev_id, :name, :hash, :prefix, :perms, :expires, ' +
      '  key_kind, device_id, bound_at, bound_host ' +
      'FROM client_keys WHERE id = :old_id');
    try
      Qry.ParamByName('dev_id').AsInteger := OwnerDevId;
      Qry.ParamByName('name').AsWideString := OldName;
      Qry.ParamByName('hash').AsWideString := NewKeyHash;
      Qry.ParamByName('prefix').AsWideString := Copy(NewRawKey, 1, 12);
      Qry.ParamByName('perms').AsWideString := OldPermissions;
      NewExpires := IncDay(Now, DefaultDays);
      Qry.ParamByName('expires').AsDateTime := NewExpires;
      Qry.ParamByName('old_id').AsInteger := AKeyId;
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    Qry := Ctx.CreateQuery('SELECT LAST_INSERT_ID() AS id');
    try
      Qry.Open;
      NewKeyId := Qry.FieldByName('id').AsInteger;
    finally
      Qry.Free;
    end;

    Ctx.Commit;
    InTx := False;
  except
    on E: Exception do
    begin
      if InTx then
      begin
        // FR#3517-#4: surface Rollback-failures (usually connection-drop) so
        // ops can distinguish "normal rollback" from "Rollback itself failed".
        // InnoDB implicit-rollback on connection-loss keeps data safe, but
        // the trace matters for incident reconstruction.
        try
          Ctx.Rollback;
        except
          on ER: Exception do
            ALogger.Log(mlWarning, Format(
              'Key rotation rollback FAILED: old_id=%d (%s) — InnoDB implicit-rollback assumed',
              [AKeyId, ER.Message]));
        end;
      end;
      ALogger.Log(mlWarning, Format(
        'Key rotation failed: old_id=%d actor_dev=%d (%s)',
        [AKeyId, AActorDevId, E.Message]));
      MxSendError(C, 500, 'rotation_failed');
      Exit;
    end;
  end;

  ALogger.Log(mlInfo, Format(
    'Key rotated: old_id=%d new_id=%d owner_dev=%d actor_dev=%d',
    [AKeyId, NewKeyId, OwnerDevId, AActorDevId]));

  // FR#3517-#2 Admin-rotate-foreign-key owner-notify: when an admin rotates
  // somebody else's key, the owner is unaware until their MCP auth starts
  // failing. Emit an urgent agent_message so the owner can contact the admin
  // for the new plaintext (which is shown only once, to the admin). NO plain-
  // text key in the payload — the owner must collect it via secure channel.
  // Post-commit best-effort: failure here must NOT abort the 201 response,
  // the rotation already succeeded.
  if AActorDevId <> OwnerDevId then
  try
    // HAVING guards the aggregate: empty set → MIN(project_id)=NULL → row
    // filtered out → zero rows inserted (instead of FK-violation on NULL).
    Qry := Ctx.CreateQuery(
      'INSERT INTO agent_messages ' +
      '(sender_session_id, sender_project_id, sender_developer_id, ' +
      ' target_project_id, target_developer_id, message_type, payload, ' +
      ' priority, expires_at) ' +
      'SELECT 0, MIN(project_id), :actor, MIN(project_id), :owner, ' +
      '       ''key_rotated_by_admin'', :pl, ''urgent'', ' +
      '       DATE_ADD(NOW(), INTERVAL 14 DAY) ' +
      'FROM developer_project_access WHERE developer_id = :owner ' +
      'HAVING MIN(project_id) IS NOT NULL');
    try
      Qry.ParamByName('actor').AsInteger := AActorDevId;
      Qry.ParamByName('owner').AsInteger := OwnerDevId;
      // Escape backslash FIRST, then double-quote, then control chars.
      // Simple inline escaper — full JSON safety via TJSONString not needed
      // because OldName is admin-entered VARCHAR(100) without newlines in
      // practice but we don't want a single backslash to break the payload.
      var SafeName: string := OldName;
      SafeName := StringReplace(SafeName, '\', '\\', [rfReplaceAll]);
      SafeName := StringReplace(SafeName, '"', '\"', [rfReplaceAll]);
      SafeName := StringReplace(SafeName, #13, '', [rfReplaceAll]);
      SafeName := StringReplace(SafeName, #10, '', [rfReplaceAll]);
      SafeName := StringReplace(SafeName, #9, ' ', [rfReplaceAll]);
      Qry.ParamByName('pl').AsWideString := Format(
        '{"type":"key_rotated_by_admin","old_key_id":%d,"new_key_id":%d,' +
        '"key_name":"%s","actor_dev_id":%d,"note":"Contact the admin for ' +
        'the new key plaintext via your agreed secure channel."}',
        [AKeyId, NewKeyId, SafeName, AActorDevId]);
      Qry.ExecSQL;
      // Audit trail: if zero rows inserted the owner has no project access
      // → we deliberately skipped (no valid target project). Log so ops knows.
      if Qry.RowsAffected = 0 then
        ALogger.Log(mlWarning, Format(
          'Key rotation owner-notify SKIPPED: owner_dev=%d has no project ' +
          'memberships (rotation itself succeeded: old_id=%d new_id=%d)',
          [OwnerDevId, AKeyId, NewKeyId]));
    finally
      Qry.Free;
    end;
  except
    on E: Exception do
      ALogger.Log(mlWarning, Format(
        'Key rotation owner-notify failed (rotation itself succeeded): ' +
        'old_id=%d new_id=%d owner=%d (%s)',
        [AKeyId, NewKeyId, OwnerDevId, E.Message]));
  end;

  Json := TJSONObject.Create;
  try
    Json.AddPair('ok', TJSONBool.Create(True));
    Json.AddPair('old_id', TJSONNumber.Create(AKeyId));
    Json.AddPair('id', TJSONNumber.Create(NewKeyId));
    Json.AddPair('key', NewRawKey); // shown ONCE
    Json.AddPair('name', OldName);
    // FR#3517-#3: carry permissions + expires_at so the admin UI needs no
    // follow-up GET; same date format as the key list (MxDateStr).
    Json.AddPair('permissions', OldPermissions);
    Json.AddPair('expires_at', FormatDateTime('dd.mm.yyyy hh:nn', NewExpires));
    MxSendJson(C, 201, Json);
  finally
    Json.Free;
  end;
end;

procedure HandleRevokeKey(const C: THttpServerContext;
  APool: TMxConnectionPool; AKeyId: Integer;
  AActorDevId: Integer; const ATrustedProxies: string; ALogger: IMxLogger);
var
  Body, Json: TJSONObject;
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Reason, ClientIP, UserAgent: string;
  ActorType: string;
  OwnerDevId: Integer;
begin
  // Caller is always admin here — admin-UI HandleLogin rejects non-admin
  // (TMxLoginResult.lrNotAdmin). Non-admin self-revoke would land on a
  // separate MCP-side endpoint not yet exposed.
  if AActorDevId <= 0 then
  begin
    MxSendError(C, 401, 'no_session');
    Exit;
  end;

  // Optional body: {"reason": "..."}
  Reason := '';
  Body := MxParseBody(C);
  try
    if (Body <> nil) and (Body.GetValue('reason') <> nil) then
      Reason := Body.GetValue<string>('reason', '');
  finally
    if Body <> nil then Body.Free;
  end;
  if Length(Reason) > 255 then
    Reason := Copy(Reason, 1, 255);

  Ctx := APool.AcquireContext;

  // Lookup the key + its owner; reject if already revoked or not found
  Qry := Ctx.CreateQuery(
    'SELECT developer_id, revoked_at FROM client_keys WHERE id = :id');
  try
    Qry.ParamByName('id').AsInteger := AKeyId;
    Qry.Open;
    if Qry.IsEmpty then
    begin
      MxSendError(C, 404, 'key_not_found');
      Exit;
    end;
    if not Qry.FieldByName('revoked_at').IsNull then
    begin
      MxSendError(C, 409, 'already_revoked');
      Exit;
    end;
    OwnerDevId := Qry.FieldByName('developer_id').AsInteger;
  finally
    Qry.Free;
  end;

  // M3.6 R1 actor-type label: 'self' when the admin is revoking their own
  // key (audit clarity), else 'admin' (revoking somebody else's key).
  if AActorDevId = OwnerDevId then
    ActorType := 'self'
  else
    ActorType := 'admin';

  ClientIP := MxGetClientIp(C, ATrustedProxies);  // BR#19105: trusted-proxy rule
  UserAgent := '';
  C.Request.Headers.GetIfExists('User-Agent', UserAgent);
  if Length(ClientIP) > 45 then ClientIP := Copy(ClientIP, 1, 45);
  if Length(UserAgent) > 255 then UserAgent := Copy(UserAgent, 1, 255);

  // Atomic UPDATE: set revoked_* fields + flip is_active OFF.
  Qry := Ctx.CreateQuery(
    'UPDATE client_keys SET ' +
    '  revoked_at = NOW(), ' +
    '  revoked_by = :actor, ' +
    '  revoked_reason = :reason, ' +
    '  revoke_ip = :ip, ' +
    '  revoke_user_agent = :ua, ' +
    '  revoke_actor_type = :atype, ' +
    '  is_active = FALSE ' +
    'WHERE id = :id AND revoked_at IS NULL');
  try
    Qry.ParamByName('actor').AsInteger := AActorDevId;
    if Reason <> '' then
      Qry.ParamByName('reason').AsWideString :=Reason
    else
    begin
      Qry.ParamByName('reason').DataType := ftString;
      Qry.ParamByName('reason').Clear;
    end;
    if ClientIP <> '' then
      Qry.ParamByName('ip').AsWideString :=ClientIP
    else
    begin
      Qry.ParamByName('ip').DataType := ftString;
      Qry.ParamByName('ip').Clear;
    end;
    if UserAgent <> '' then
      Qry.ParamByName('ua').AsWideString :=UserAgent
    else
    begin
      Qry.ParamByName('ua').DataType := ftString;
      Qry.ParamByName('ua').Clear;
    end;
    Qry.ParamByName('atype').AsWideString :=ActorType;
    Qry.ParamByName('id').AsInteger := AKeyId;
    Qry.ExecSQL;
    // Bug#3350: TOCTOU — lost revoke race between pre-SELECT and UPDATE
    if Qry.RowsAffected = 0 then
    begin
      MxSendError(C, 409, 'already_revoked');
      Exit;
    end;
  finally
    Qry.Free;
  end;

  ALogger.Log(mlInfo, Format(
    'Key revoked: id=%d actor_dev=%d type=%s reason=%s',
    [AKeyId, AActorDevId, ActorType, Reason]));

  Json := TJSONObject.Create;
  try
    Json.AddPair('ok', TJSONBool.Create(True));
    Json.AddPair('id', TJSONNumber.Create(AKeyId));
    Json.AddPair('revoked_actor_type', ActorType);
    MxSendJson(C, 200, Json);
  finally
    Json.Free;
  end;
end;

end.
