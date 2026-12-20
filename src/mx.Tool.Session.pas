unit mx.Tool.Session;

interface

uses
  System.SysUtils, System.JSON, System.DateUtils, System.Variants,
  Data.DB,
  FireDAC.Comp.Client,
  mx.Types, mx.Errors, mx.Data.Pool, mx.Logic.AccessControl;

function HandleSessionStart(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
function HandleSessionSave(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
function HandleSessionDelta(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;

implementation

uses
  mx.Data.Params;

// ---------------------------------------------------------------------------
// mx_session_start — Start a new session for a project
// ---------------------------------------------------------------------------
// FR#14550 (B): every session-boundary response carries the server clock in
// BOTH bases, so a client never has to guess which zone a timestamp is in.
//   server_now_utc   — ISO 8601 with Z (what orchestrate-state / `since` expect)
//   server_now_local — DB-local 'yyyy-mm-dd hh:nn:ss' (the base of updated_at,
//                      created_at, content_changed_at in every response)
// The pair is the contract: local minus utc == the offset every DB timestamp
// in this response carries.
procedure AddServerClock(AData: TJSONObject);
var
  NowLocal: TDateTime;
begin
  NowLocal := Now;
  AData.AddPair('server_now_utc',
    FormatDateTime('yyyy-mm-dd"T"hh:nn:ss"Z"',
      TTimeZone.Local.ToUniversalTime(NowLocal)));
  AData.AddPair('server_now_local',
    FormatDateTime('yyyy-mm-dd hh:nn:ss', NowLocal));
end;

// "within 24 hours" / "in N days" for the key-expiry session warning.
function KeyExpiryInText(AExpiresAt: TDateTime): string;
var
  Days: Integer;
begin
  Days := DaysBetween(Now, AExpiresAt);
  if Days = 0 then
    Result := 'within 24 hours'
  else
    Result := 'in ' + IntToStr(Days) + ' days';
end;

function HandleSessionStart(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
var
  Qry: TFDQuery;
  ProjectSlug, InstanceId, SQL, Since: string;
  ProjectId, SessionId: Integer;
  Data, Stats: TJSONObject;
  Recent, Workflows, Notes, TagArr: TJSONArray;
  Row: TJSONObject;
  Guid: TGUID;
  IncludeBriefing, IncludeNotes: Boolean;
begin
  ProjectSlug := AParams.GetValue<string>('project', '');
  if ProjectSlug = '' then
    raise EMxValidation.Create('Parameter "project" is required');
  IncludeBriefing := AParams.GetValue<Boolean>('include_briefing', True);
  IncludeNotes := AParams.GetValue<Boolean>('include_notes', False);
  Since := Trim(AParams.GetValue<string>('since', ''));
  // Parse once and bind as TDateTime (server local, the base of updated_at).
  var SinceDT: TDateTime := 0;
  if Since <> '' then
    SinceDT := MxParseSince(Since);
  var SetupVersion := AParams.GetValue<string>('setup_version', '');

  // Generate UUID (without braces)
  CreateGUID(Guid);
  InstanceId := GUIDToString(Guid);
  InstanceId := Copy(InstanceId, 2, Length(InstanceId) - 2);

  // Insert session (project lookup inside TX for TOCTOU safety)
  AContext.StartTransaction;
  try
    // Look up project
    Qry := AContext.CreateQuery(
      'SELECT id, is_active FROM projects WHERE slug = :slug');
    try
      Qry.ParamByName('slug').AsWideString :=ProjectSlug;
      Qry.Open;
      if Qry.IsEmpty then
        raise EMxNotFound.Create('Project not found: ' + ProjectSlug);
      ProjectId := Qry.FieldByName('id').AsInteger;

      // ACL: check read access to start a session
      if not AContext.AccessControl.CheckProject(ProjectId, alReadOnly) then
        raise EMxAccessDenied.Create(ProjectSlug, alReadOnly);

      // Spec#13054: archived projects reject new sessions (ACL-checked first,
      // so the archived state is only revealed to authorized callers).
      if not Qry.FieldByName('is_active').AsBoolean then
        raise EMxConflict.Create('Project "' + ProjectSlug + '" is archived. ' +
          'Use mx_archive_project with restore=true to reactivate it.');
    finally
      Qry.Free;
    end;

    Qry := AContext.CreateQuery(
      'INSERT INTO sessions (project_id, instance_id, developer_id, client_key_id, setup_version, started_at) ' +
      'VALUES (:proj_id, :inst_id, :dev_id, :key_id, :setup_ver, NOW())');
    try
      Qry.ParamByName('proj_id').AsInteger := ProjectId;
      Qry.ParamByName('inst_id').AsWideString :=InstanceId;
      Qry.ParamByName('dev_id').AsInteger := MxGetThreadAuth.DeveloperId;
      Qry.ParamByName('key_id').DataType := ftInteger;
      if MxGetThreadAuth.KeyId > 0 then
        Qry.ParamByName('key_id').AsInteger := MxGetThreadAuth.KeyId
      else
        Qry.ParamByName('key_id').Clear;
      if SetupVersion <> '' then
        Qry.ParamByName('setup_ver').AsWideString :=SetupVersion
      else
      begin
        Qry.ParamByName('setup_ver').DataType := ftString;
        Qry.ParamByName('setup_ver').Clear;
      end;
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    // Get generated session ID
    Qry := AContext.CreateQuery('SELECT LAST_INSERT_ID() AS session_id');
    try
      Qry.Open;
      SessionId := Qry.FieldByName('session_id').AsInteger;
      if SessionId < 1 then
        raise EMxInternal.Create('LAST_INSERT_ID returned invalid value');
    finally
      Qry.Free;
    end;

    AContext.Commit;
  except
    AContext.Rollback;
    raise;
  end;

  Data := TJSONObject.Create;
  try
    Data.AddPair('session_id', TJSONNumber.Create(SessionId));
    Data.AddPair('instance_id', InstanceId);
    Data.AddPair('project', ProjectSlug);
    AddServerClock(Data); // FR#14550 (B)

    // #12: Compound — include briefing + active workflows (saves 2-3 calls)
    if IncludeBriefing then
    begin
      // doc_type_counts
      Qry := AContext.CreateQuery(
        'SELECT doc_type, COUNT(*) AS cnt FROM documents ' +
        'WHERE project_id = :proj_id AND status <> ''deleted'' ' +
        'GROUP BY doc_type ORDER BY cnt DESC');
      try
        Qry.ParamByName('proj_id').AsInteger := ProjectId;
        Qry.Open;
        Stats := TJSONObject.Create;
        while not Qry.Eof do
        begin
          Stats.AddPair(Qry.FieldByName('doc_type').AsString,
            TJSONNumber.Create(Qry.FieldByName('cnt').AsInteger));
          Qry.Next;
        end;
        Data.AddPair('doc_type_counts', Stats);
      finally
        Qry.Free;
      end;

      // recent_changes (last 10, or filtered by since)
      if Since <> '' then
      begin
        SQL := 'SELECT d.id, d.doc_type, d.title, d.updated_at FROM documents d ' +
          'WHERE d.project_id = :proj_id AND d.status <> ''deleted'' ' +
          'AND d.updated_at > :since ORDER BY d.updated_at DESC LIMIT 20';
        Qry := AContext.CreateQuery(SQL);
        Qry.ParamByName('proj_id').AsInteger := ProjectId;
        Qry.ParamByName('since').AsDateTime := SinceDT;
      end
      else
      begin
        Qry := AContext.CreateQuery(
          'SELECT d.id, d.doc_type, d.title, d.updated_at FROM documents d ' +
          'WHERE d.project_id = :proj_id AND d.status <> ''deleted'' ' +
          'ORDER BY d.updated_at DESC LIMIT 10');
        Qry.ParamByName('proj_id').AsInteger := ProjectId;
      end;
      try
        Qry.Open;
        Recent := TJSONArray.Create;
        while not Qry.Eof do
        begin
          Row := TJSONObject.Create;
          Row.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
          Row.AddPair('doc_type', Qry.FieldByName('doc_type').AsString);
          Row.AddPair('title', Qry.FieldByName('title').AsString);
          Row.AddPair('updated_at', Qry.FieldByName('updated_at').AsString);
          Recent.Add(Row);
          Qry.Next;
        end;
        Data.AddPair('recent_changes', Recent);
      finally
        Qry.Free;
      end;

      // unchanged_count (only when since is provided)
      if Since <> '' then
      begin
        Qry := AContext.CreateQuery(
          'SELECT COUNT(*) AS cnt FROM documents ' +
          'WHERE project_id = :proj_id AND status <> ''deleted'' ' +
          'AND updated_at <= :since');
        try
          Qry.ParamByName('proj_id').AsInteger := ProjectId;
          Qry.ParamByName('since').AsDateTime := SinceDT;
          Qry.Open;
          Data.AddPair('unchanged_count',
            TJSONNumber.Create(Qry.FieldByName('cnt').AsInteger));
        finally
          Qry.Free;
        end;
      end;

      // active_workflows (Bug#3659: use documents.status SSoT, drop content-LIKE)
      Qry := AContext.CreateQuery(
        'SELECT d.id, d.title, d.summary_l1 FROM documents d ' +
        'WHERE d.project_id = :proj_id AND d.doc_type = ''workflow_log'' ' +
        'AND d.status = ''active'' ' +
        'ORDER BY d.updated_at DESC LIMIT 5');
      try
        Qry.ParamByName('proj_id').AsInteger := ProjectId;
        Qry.Open;
        Workflows := TJSONArray.Create;
        while not Qry.Eof do
        begin
          Row := TJSONObject.Create;
          Row.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
          Row.AddPair('title', Qry.FieldByName('title').AsString);
          Row.AddPair('summary_l1', Qry.FieldByName('summary_l1').AsString);
          Workflows.Add(Row);
          Qry.Next;
        end;
        Data.AddPair('active_workflows', Workflows);
      finally
        Qry.Free;
      end;

      // Lesson Injection (Spec#1198): Top lessons for session briefing.
      // Slim rows only (id/title/summary/severity): the full lesson_data JSON
      // was ~6k tokens per session start, identical every session (stable
      // severity order), and the recall gate delivers full lessons on demand
      // by file relevance (FR#14640). Session 1141 token audit.
      Qry := AContext.CreateQuery(
        'SELECT d.id, d.title, d.summary_l1, d.confidence, ' +
        '  JSON_UNQUOTE(JSON_EXTRACT(d.lesson_data, ''$.severity'')) AS severity, ' +
        '  d.violation_count, d.success_count ' +
        'FROM documents d ' +
        'WHERE d.doc_type = ''lesson'' AND d.status <> ''deleted'' ' +
        '  AND (d.project_id = :pid OR d.project_id = ' +
        '    (SELECT id FROM projects WHERE slug = ''_global'' LIMIT 1)) ' +
        'ORDER BY ' +
        '  CASE WHEN JSON_UNQUOTE(JSON_EXTRACT(d.lesson_data, ''$.severity'')) = ''critical'' THEN 0 ' +
        '       WHEN JSON_UNQUOTE(JSON_EXTRACT(d.lesson_data, ''$.severity'')) = ''high'' THEN 1 ' +
        '       WHEN JSON_UNQUOTE(JSON_EXTRACT(d.lesson_data, ''$.severity'')) = ''medium'' THEN 2 ' +
        '       ELSE 3 END, ' +
        '  d.violation_count DESC, d.created_at DESC ' +
        'LIMIT 10');
      try
        Qry.ParamByName('pid').AsInteger := ProjectId;
        Qry.Open;
        var Lessons := TJSONArray.Create;
        while not Qry.Eof do
        begin
          Row := TJSONObject.Create;
          Row.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
          Row.AddPair('title', Qry.FieldByName('title').AsString);
          if Qry.FieldByName('summary_l1').AsString <> '' then
            Row.AddPair('summary', Qry.FieldByName('summary_l1').AsString);
          if Qry.FieldByName('severity').AsString <> '' then
            Row.AddPair('severity', Qry.FieldByName('severity').AsString);
          Row.AddPair('violation_count',
            TJSONNumber.Create(Qry.FieldByName('violation_count').AsInteger));
          Lessons.Add(Row);
          Qry.Next;
        end;
        Data.AddPair('lessons', Lessons);
      finally
        Qry.Free;
      end;
    end;

    // #12 Compound: include_notes (note, bugreport, feature_request with tags)
    if IncludeNotes then
    begin
      SQL := 'SELECT d.id, d.doc_type, d.title, d.slug, d.status, d.updated_at ' +
        'FROM documents d ' +
        'WHERE d.project_id = :proj_id ' +
        'AND d.doc_type IN (''note'', ''bugreport'', ''feature_request'') ' +
        'AND d.status <> ''deleted''';
      if Since <> '' then
        SQL := SQL + ' AND d.updated_at > :since';
      SQL := SQL + ' ORDER BY d.updated_at DESC LIMIT 50';
      Qry := AContext.CreateQuery(SQL);
      try
        Qry.ParamByName('proj_id').AsInteger := ProjectId;
        if Since <> '' then
          Qry.ParamByName('since').AsDateTime := SinceDT;
        Qry.Open;
        Notes := TJSONArray.Create;
        while not Qry.Eof do
        begin
          Row := TJSONObject.Create;
          Row.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
          Row.AddPair('doc_type', Qry.FieldByName('doc_type').AsString);
          Row.AddPair('title', Qry.FieldByName('title').AsString);
          Row.AddPair('slug', Qry.FieldByName('slug').AsString);
          Row.AddPair('status', Qry.FieldByName('status').AsString);
          Row.AddPair('updated_at', Qry.FieldByName('updated_at').AsString);
          // Inline tags
          TagArr := TJSONArray.Create;
          var TagQry := AContext.CreateQuery(
            'SELECT tag FROM doc_tags WHERE doc_id = :did ORDER BY tag');
          try
            TagQry.ParamByName('did').AsInteger :=
              Qry.FieldByName('id').AsInteger;
            TagQry.Open;
            while not TagQry.Eof do
            begin
              TagArr.Add(TagQry.FieldByName('tag').AsString);
              TagQry.Next;
            end;
          finally
            TagQry.Free;
          end;
          Row.AddPair('tags', TagArr);
          Notes.Add(Row);
          Qry.Next;
        end;
        Data.AddPair('notes', Notes);
      finally
        Qry.Free;
      end;
    end;

    // Multi-Agent: active_peers on related projects + auto-join
    try
      Qry := AContext.CreateQuery(
        'SELECT DISTINCT p.id AS peer_project_id, p.slug AS project_slug, ' +
        '  p.name AS project_name, ' +
        '  s.id AS peer_session_id, s.started_at, pr.relation_type ' +
        'FROM sessions s ' +
        'JOIN projects p ON s.project_id = p.id ' +
        'JOIN project_relations pr ON ' +
        '  (pr.source_project_id = :pid AND pr.target_project_id = s.project_id) ' +
        '  OR (pr.target_project_id = :pid2 AND pr.source_project_id = s.project_id) ' +
        'WHERE s.ended_at IS NULL ' +
        '  AND (s.last_heartbeat IS NULL OR s.last_heartbeat > DATE_SUB(NOW(), INTERVAL 5 MINUTE)) ' +
        '  AND s.project_id != :pid3 ' +
        'ORDER BY s.started_at DESC');
      try
        Qry.ParamByName('pid').AsInteger := ProjectId;
        Qry.ParamByName('pid2').AsInteger := ProjectId;
        Qry.ParamByName('pid3').AsInteger := ProjectId;
        Qry.Open;

        var Peers := TJSONArray.Create;
        while not Qry.Eof do
        begin
          Row := TJSONObject.Create;
          Row.AddPair('project', Qry.FieldByName('project_slug').AsString);
          Row.AddPair('project_name', Qry.FieldByName('project_name').AsString);
          Row.AddPair('session_id',
            TJSONNumber.Create(Qry.FieldByName('peer_session_id').AsInteger));
          Row.AddPair('started_at', Qry.FieldByName('started_at').AsString);
          Row.AddPair('relation_type', Qry.FieldByName('relation_type').AsString);
          Peers.Add(Row);

          // Auto-join: notify each active peer
          try
            var JoinQry := AContext.CreateQuery(
              'INSERT INTO agent_messages ' +
              '(sender_session_id, sender_project_id, sender_developer_id, ' +
              ' target_project_id, message_type, payload, priority, expires_at) ' +
              'VALUES (:sid, :spid, :did, :tpid, ''join'', :payload, ' +
              ' ''normal'', DATE_ADD(NOW(), INTERVAL 1 HOUR))');
            try
              JoinQry.ParamByName('sid').AsInteger := SessionId;
              JoinQry.ParamByName('spid').AsInteger := ProjectId;
              JoinQry.ParamByName('did').AsInteger := MxGetThreadAuth.DeveloperId;
              JoinQry.ParamByName('tpid').AsInteger :=
                Qry.FieldByName('peer_project_id').AsInteger;
              JoinQry.ParamByName('payload').AsWideString :=
                '{"project":"' + ProjectSlug + '","session_id":' +
                IntToStr(SessionId) + '}';
              JoinQry.ExecSQL;
            finally
              JoinQry.Free;
            end;
          except
            // Non-critical: don't fail session_start if join fails
          end;

          Qry.Next;
        end;
        Data.AddPair('active_peers', Peers);
      finally
        Qry.Free;
      end;
    except
      on E: Exception do
      begin
        // Non-critical: don't fail session_start if peers query fails
        Data.AddPair('active_peers', TJSONArray.Create);
        AContext.Logger.Log(mlWarning,
          '[mx_session_start] active_peers query failed: ' + E.Message);
      end;
    end;

    // Heartbeat: set initial heartbeat for this session
    try
      Qry := AContext.CreateQuery(
        'UPDATE sessions SET last_heartbeat = NOW() WHERE id = :sid');
      try
        Qry.ParamByName('sid').AsInteger := SessionId;
        Qry.ExecSQL;
      finally
        Qry.Free;
      end;
    except
      // Non-critical
    end;

    // Prefetch candidates (pre-calculated at boot time)
    if IncludeBriefing then
    begin
      try
        Qry := AContext.CreateQuery(
          'SELECT ap.doc_id, d.title, d.doc_type, ap.score, ap.reason, ' +
          '  d.summary_l2, d.project_id AS doc_project_id ' +
          'FROM access_patterns ap ' +
          'JOIN documents d ON d.id = ap.doc_id ' +
          'WHERE ap.project_id = :pid AND d.status <> ''deleted'' ' +
          'ORDER BY ap.score DESC LIMIT 15');
        try
          Qry.ParamByName('pid').AsInteger := ProjectId;
          Qry.Open;
          var Prefetch := TJSONArray.Create;
          while not Qry.Eof do
          begin
            // Bug#17686: linked ADRs may live in another project - skip
            // candidates the caller cannot read.
            if not AContext.AccessControl.CheckProject(
                     Qry.FieldByName('doc_project_id').AsInteger, alReadOnly) then
            begin
              Qry.Next;
              Continue;
            end;
            Row := TJSONObject.Create;
            Row.AddPair('doc_id',
              TJSONNumber.Create(Qry.FieldByName('doc_id').AsInteger));
            Row.AddPair('title', Qry.FieldByName('title').AsString);
            Row.AddPair('doc_type', Qry.FieldByName('doc_type').AsString);
            Row.AddPair('score',
              TJSONNumber.Create(Qry.FieldByName('score').AsFloat));
            Row.AddPair('reason', Qry.FieldByName('reason').AsString);
            Row.AddPair('summary_l2', Qry.FieldByName('summary_l2').AsString);
            Prefetch.Add(Row);
            Qry.Next;
          end;
          Data.AddPair('prefetch_candidates', Prefetch);
        finally
          Qry.Free;
        end;
      except
        on E: Exception do
        begin
          Data.AddPair('prefetch_candidates', TJSONArray.Create);
          AContext.Logger.Log(mlWarning,
            '[mx_session_start] prefetch query failed: ' + E.Message);
        end;
      end;
    end;

    Result := MxSuccessResponse(Data);
  except
    Data.Free;
    raise;
  end;

  // Key-expiry notice for the key in use. Sits outside the try/except above:
  // Data is owned by Result from MxSuccessResponse on.
  try
    var KeyAuth := MxGetThreadAuth;
    if KeyAuth.ExpiresAt > 0 then
    begin
      if KeyAuth.AuthReason = AR_KEY_EXPIRED_GRACE then
        (Result.GetValue('warnings') as TJSONArray).Add(Format(
          'API key ''%s'' expired %s: read-only until %s, then rejected - ' +
          'renew it in the admin UI now',
          [KeyAuth.KeyName,
           FormatDateTime('dd.mm.yyyy hh:nn', KeyAuth.ExpiresAt),
           FormatDateTime('dd.mm.yyyy hh:nn', IncHour(KeyAuth.ExpiresAt, 24))]))
      else if (KeyAuth.ExpiresAt > Now)
          and (KeyAuth.ExpiresAt <= IncDay(Now, 14)) then
        (Result.GetValue('warnings') as TJSONArray).Add(Format(
          'API key ''%s'' expires %s (%s) - renew it in the admin UI',
          [KeyAuth.KeyName,
           FormatDateTime('dd.mm.yyyy hh:nn', KeyAuth.ExpiresAt),
           KeyExpiryInText(KeyAuth.ExpiresAt)]));
    end;
  except
    on E: Exception do
      AContext.Logger.Log(mlWarning,
        '[mx_session_start] key-expiry warning failed: ' + E.Message);
  end;
end;

// ---------------------------------------------------------------------------
// mx_session_save — End and persist a session with summary
// ---------------------------------------------------------------------------
function HandleSessionSave(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
var
  Qry: TFDQuery;
  SessionId, ProjectId: Integer;
  Summary, ProjectSlug: string;
  Data: TJSONObject;
begin
  SessionId := AParams.GetValue<Integer>('session_id', 0);
  Summary := AParams.GetValue<string>('summary', '');
  ProjectId := 0;
  ProjectSlug := '';

  if SessionId < 1 then
    raise EMxValidation.Create('Parameter "session_id" is required');
  if Summary = '' then
    raise EMxValidation.Create('Parameter "summary" is required');

  // Verify + update in single transaction (race condition protection)
  AContext.StartTransaction;
  try
    Qry := AContext.CreateQuery(
      'SELECT s.id, s.project_id, p.slug AS project_slug, s.ended_at ' +
      'FROM sessions s JOIN projects p ON s.project_id = p.id ' +
      'WHERE s.id = :sid FOR UPDATE');
    try
      Qry.ParamByName('sid').AsInteger := SessionId;
      Qry.Open;
      if Qry.IsEmpty then
        raise EMxNotFound.Create('Session not found: ' + IntToStr(SessionId));
      if not Qry.FieldByName('ended_at').IsNull then
        raise EMxConflict.Create('Session already ended: ' + IntToStr(SessionId));

      ProjectId := Qry.FieldByName('project_id').AsInteger;
      ProjectSlug := Qry.FieldByName('project_slug').AsString;

      // ACL: check write access (saving a session modifies project data)
      if not AContext.AccessControl.CheckProject(ProjectId, alReadWrite) then
        raise EMxAccessDenied.Create(ProjectSlug, alReadWrite);
    finally
      Qry.Free;
    end;

    Qry := AContext.CreateQuery(
      'UPDATE sessions SET ended_at = NOW(), summary = :summary ' +
      'WHERE id = :sid AND ended_at IS NULL');
    try
      BindLargeText(Qry.ParamByName('summary'), Summary);
      Qry.ParamByName('sid').AsInteger := SessionId;
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    AContext.Commit;
  except
    AContext.Rollback;
    raise;
  end;

  // Multi-Agent: auto-leave to active peers + archive own pending messages
  if ProjectId > 0 then
  begin
    try
      // Send leave to all related projects with active sessions
      Qry := AContext.CreateQuery(
        'INSERT INTO agent_messages ' +
        '(sender_session_id, sender_project_id, sender_developer_id, ' +
        ' target_project_id, message_type, payload, priority, expires_at) ' +
        'SELECT :sid, :spid, :did, p.id, ''leave'', ' +
        '  :payload, ''normal'', DATE_ADD(NOW(), INTERVAL 1 HOUR) ' +
        'FROM sessions s ' +
        'JOIN projects p ON s.project_id = p.id ' +
        'JOIN project_relations pr ON ' +
        '  (pr.source_project_id = :pid AND pr.target_project_id = s.project_id) ' +
        '  OR (pr.target_project_id = :pid2 AND pr.source_project_id = s.project_id) ' +
        'WHERE s.ended_at IS NULL AND s.project_id != :pid3 ' +
        '  AND (s.last_heartbeat IS NULL OR s.last_heartbeat > DATE_SUB(NOW(), INTERVAL 5 MINUTE))');
      try
        Qry.ParamByName('sid').AsInteger := SessionId;
        Qry.ParamByName('spid').AsInteger := ProjectId;
        Qry.ParamByName('did').AsInteger := MxGetThreadAuth.DeveloperId;
        Qry.ParamByName('payload').AsWideString :=
          '{"project":"' + ProjectSlug + '","session_id":' +
          IntToStr(SessionId) + '}';
        Qry.ParamByName('pid').AsInteger := ProjectId;
        Qry.ParamByName('pid2').AsInteger := ProjectId;
        Qry.ParamByName('pid3').AsInteger := ProjectId;
        Qry.ExecSQL;
      finally
        Qry.Free;
      end;

      // Archive own unread incoming messages
      Qry := AContext.CreateQuery(
        'UPDATE agent_messages SET status = ''archived'' ' +
        'WHERE target_project_id = :pid AND status = ''pending''');
      try
        Qry.ParamByName('pid').AsInteger := ProjectId;
        Qry.ExecSQL;
      finally
        Qry.Free;
      end;
    except
      on E: Exception do
        AContext.Logger.Log(mlWarning,
          '[mx_session_save] auto-leave failed: ' + E.Message);
    end;
  end;

  Data := TJSONObject.Create;
  try
    Data.AddPair('session_id', TJSONNumber.Create(SessionId));
    Data.AddPair('status', 'closed');
    Result := MxSuccessResponse(Data);
  except
    Data.Free;
    raise;
  end;
end;

// ---------------------------------------------------------------------------
// mx_session_delta — Changes since a session boundary for a project
// ---------------------------------------------------------------------------
// Cutoff resolution (in priority order):
//   1. Explicit `since` ISO timestamp param
//   2. `started_at` of session passed via `session_id`
//   3. `started_at` of the most recent OTHER session for this project
//   4. NOW() - 24h fallback
//
// Response is metadata-only (id, doc_type, slug, title, status, updated_at)
// — no summary_l1 / content. Use mx_detail/mx_search for body retrieval.
// LIMIT defaults to 50, max 200.
function HandleSessionDelta(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
var
  Qry: TFDQuery;
  ProjectSlug, SinceStr: string;
  ProjectId, SessionId, MaxLimit, TotalChanges: Integer;
  Cutoff: TDateTime;
  HasCutoff: Boolean;
  Data: TJSONObject;
  Changes: TJSONArray;
  Row: TJSONObject;
begin
  ProjectSlug := AParams.GetValue<string>('project', '');
  if ProjectSlug = '' then
    raise EMxValidation.Create('Parameter "project" is required');
  SessionId := AParams.GetValue<Integer>('session_id', 0);
  SinceStr := Trim(AParams.GetValue<string>('since', ''));
  MaxLimit := AParams.GetValue<Integer>('limit', 50);
  if MaxLimit < 1 then MaxLimit := 1;
  if MaxLimit > 200 then MaxLimit := 200;

  // Look up project
  Qry := AContext.CreateQuery(
    'SELECT id FROM projects WHERE slug = :slug');
  try
    Qry.ParamByName('slug').AsWideString :=ProjectSlug;
    Qry.Open;
    if Qry.IsEmpty then
      raise EMxNotFound.Create('Project not found: ' + ProjectSlug);
    ProjectId := Qry.FieldByName('id').AsInteger;
  finally
    Qry.Free;
  end;

  // ACL: check read access
  if not AContext.AccessControl.CheckProject(ProjectId, alReadOnly) then
    raise EMxAccessDenied.Create(ProjectSlug, alReadOnly);

  // Resolve cutoff
  HasCutoff := False;
  Cutoff := 0;

  // 1. Explicit since param wins
  if SinceStr <> '' then
  begin
    Cutoff := MxParseSince(SinceStr);
    HasCutoff := True;
  end;

  // 2. session_id given: use its started_at — but only if it belongs to the
  //    same project (ACL: prevent leaking foreign session timestamps)
  if (not HasCutoff) and (SessionId > 0) then
  begin
    Qry := AContext.CreateQuery(
      'SELECT started_at FROM sessions ' +
      'WHERE id = :sid AND project_id = :pid');
    try
      Qry.ParamByName('sid').AsInteger := SessionId;
      Qry.ParamByName('pid').AsInteger := ProjectId;
      Qry.Open;
      if not Qry.IsEmpty then
      begin
        Cutoff := Qry.FieldByName('started_at').AsDateTime;
        HasCutoff := True;
      end;
    finally
      Qry.Free;
    end;
  end;

  // 3. Fallback: most recent OTHER session for this project (excludes the
  //    one passed via session_id, if any). Robust against unset ended_at.
  if not HasCutoff then
  begin
    if SessionId > 0 then
      Qry := AContext.CreateQuery(
        'SELECT started_at FROM sessions ' +
        'WHERE project_id = :pid AND id <> :sid ' +
        'ORDER BY started_at DESC LIMIT 1')
    else
      Qry := AContext.CreateQuery(
        'SELECT started_at FROM sessions ' +
        'WHERE project_id = :pid ' +
        'ORDER BY started_at DESC LIMIT 1');
    try
      Qry.ParamByName('pid').AsInteger := ProjectId;
      if SessionId > 0 then
        Qry.ParamByName('sid').AsInteger := SessionId;
      Qry.Open;
      if not Qry.IsEmpty then
      begin
        Cutoff := Qry.FieldByName('started_at').AsDateTime;
        HasCutoff := True;
      end;
    finally
      Qry.Free;
    end;
  end;

  // 4. Final fallback: no prior session for this project (bootstrap/onboarding).
  //    Use distant past so all project docs are returned (capped by LIMIT).
  //    Mirrors legacy "no prior session → all docs" behavior.
  if not HasCutoff then
    Cutoff := EncodeDate(2000, 1, 1);

  // Count first, unbounded by :max_rows. `changes` is a page; `total_changes`
  // is the whole set. Callers use it as a magnitude (e.g. mxSave's tracker-gap
  // guard) and cannot distinguish a full page from a truncated one otherwise.
  TotalChanges := 0;
  Qry := AContext.CreateQuery(
    'SELECT COUNT(*) AS n ' +
    'FROM documents d ' +
    'WHERE d.project_id = :proj_id ' +
    '  AND d.status <> ''deleted'' ' +
    '  AND d.updated_at > :since');
  try
    Qry.ParamByName('proj_id').AsInteger := ProjectId;
    Qry.ParamByName('since').AsDateTime := Cutoff;
    Qry.Open;
    if not Qry.IsEmpty then
      TotalChanges := Qry.FieldByName('n').AsInteger;
  finally
    Qry.Free;
  end;

  // Fetch changes (metadata only — no summary_l1 / content)
  Qry := AContext.CreateQuery(
    'SELECT d.id, d.doc_type, d.slug, d.title, d.status, d.updated_at ' +
    'FROM documents d ' +
    'WHERE d.project_id = :proj_id ' +
    '  AND d.status <> ''deleted'' ' +
    '  AND d.updated_at > :since ' +
    'ORDER BY d.updated_at DESC ' +
    'LIMIT :max_rows');
  try
    Qry.ParamByName('proj_id').AsInteger := ProjectId;
    Qry.ParamByName('since').AsDateTime := Cutoff;
    Qry.ParamByName('max_rows').AsInteger := MaxLimit;
    Qry.Open;

    Data := TJSONObject.Create;
    try
      Data.AddPair('project', ProjectSlug);
      Data.AddPair('since',
        FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', Cutoff));
      AddServerClock(Data); // FR#14550 (B)
      Data.AddPair('limit', TJSONNumber.Create(MaxLimit));
      Data.AddPair('total_changes',
        TJSONNumber.Create(TotalChanges));

      Changes := TJSONArray.Create;
      while not Qry.Eof do
      begin
        Row := TJSONObject.Create;
        Row.AddPair('id', TJSONNumber.Create(Qry.FieldByName('id').AsInteger));
        Row.AddPair('doc_type', Qry.FieldByName('doc_type').AsString);
        Row.AddPair('slug', Qry.FieldByName('slug').AsString);
        Row.AddPair('title', Qry.FieldByName('title').AsString);
        Row.AddPair('status', Qry.FieldByName('status').AsString);
        Row.AddPair('updated_at', Qry.FieldByName('updated_at').AsString);
        Changes.Add(Row);
        Qry.Next;
      end;
      Data.AddPair('changes', Changes);

      Result := MxSuccessResponse(Data);
    except
      Data.Free;
      raise;
    end;

    // FR#14550 (C): fail LOUD on a future cutoff. A DB-local timestamp sent
    // with a Z suffix lands UTC_OFFSET hours ahead of server time; the query
    // then legitimately matches nothing and total_changes=0 reads as "all
    // saved" (observed twice, mxSave tracker-gap guard blind). Only an
    // explicit `since` can do this — session started_at is server-stamped.
    // Tolerance 1 min covers clock skew between client and server.
    // Sits OUTSIDE the try/except above on purpose: Data is owned by Result
    // from MxSuccessResponse on, so a raise here must not reach `Data.Free`.
    if (SinceStr <> '') and (Cutoff > IncMinute(Now, 1)) then
      (Result.GetValue('warnings') as TJSONArray).Add(Format(
        'since %s lies %d min in the FUTURE of server local time %s -- ' +
        'total_changes=%d is meaningless. Likely a DB-local timestamp ' +
        'labelled Z; derive since from server_now_utc.',
        [FormatDateTime('yyyy-mm-dd"T"hh:nn:ss', Cutoff),
         MinutesBetween(Cutoff, Now),
         FormatDateTime('yyyy-mm-dd hh:nn:ss', Now),
         TotalChanges]));
  finally
    Qry.Free;
  end;
end;

end.
