unit mx.Tool.Registry;

interface

uses
  System.SysUtils, System.JSON, Data.DB,
  mx.Types, mx.Errors, mx.Data.Pool, mx.MCP.Schema,
  mx.Intelligence.AIBatch;

type
  TMxToolRegistry = class
  public
    class procedure RegisterAll(ARegistry: TMxMcpRegistry);
  end;

  function SafeExecute(AHandler: TMxToolHandler; const AParams: TJSONObject;
    APool: TMxConnectionPool; ALogger: IMxLogger): TJSONObject;
  function StripCompactWrapper(AResponse: TJSONObject): string;
  // Tool-result text for the model: non-ASCII stays literal (no \uXXXX, ~4% of
  // result chars measured 2026-09-24). The JSON-RPC envelope around it is still
  // serialized with the default ToJSON, so the wire stays ASCII-only.
  function ToolResultJson(AValue: TJSONValue): string;

implementation

uses
  FireDAC.Stan.Error, FireDAC.Comp.Client,
  mx.Logic.AccessControl,
  mx.Tool.Read, mx.Tool.Write, mx.Tool.Write.Meta, mx.Tool.Write.Batch,
  mx.Tool.Session,
  mx.Tool.Env, mx.Tool.Migrate, mx.Tool.Onboard,
  mx.Tool.Trace, mx.Tool.ProjectRelation, mx.Tool.Agent,
  mx.Tool.SkillEvolution,
  mx.Tool.Recall,
  mx.Tool.Graph,
  mx.Tool.Fetch,
  mx.Tool.Notes,
  mx.Tool.Keys;

{ SafeExecute }

// Denial log context: key id and developer id only (never key material).
function DenialLogContext(const AAuth: TMxAuthResult): string;
begin
  Result := Format(' [key_id=%d developer_id=%d', [AAuth.KeyId, AAuth.DeveloperId]);
  if AAuth.AuthReason = AR_KEY_EXPIRED_GRACE then
    Result := Result + ' reason=' + AR_KEY_EXPIRED_GRACE;
  Result := Result + ']';
end;

function DenialClientSuffix(const AAuth: TMxAuthResult): string;
begin
  if AAuth.AuthReason = AR_KEY_EXPIRED_GRACE then
    Result := ' (API key expired: write access suspended during the 24h grace - renew the key)'
  else
    Result := '';
end;

function SafeExecute(AHandler: TMxToolHandler; const AParams: TJSONObject;
  APool: TMxConnectionPool; ALogger: IMxLogger): TJSONObject;
var
  Ctx: IMxDbContext;
  Auth: TMxAuthResult;
  SessionId: Integer;
  Qry: TFDQuery;
  FilePath: string;
begin
  try
    Auth := MxGetThreadAuth;
    Ctx := APool.AcquireAuthContext(Auth, ALogger);
    Result := AHandler(AParams, Ctx);

    // Heartbeat: refresh last_heartbeat if session_id was passed
    SessionId := AParams.GetValue<Integer>('session_id', 0);
    if SessionId > 0 then
    begin
      try
        Qry := Ctx.CreateQuery(
          'UPDATE sessions SET last_heartbeat = NOW() WHERE id = :sid AND ended_at IS NULL');
        try
          Qry.ParamByName('sid').AsInteger := SessionId;
          Qry.ExecSQL;
        finally
          Qry.Free;
        end;
      except
        // Non-critical: don't fail the tool call if heartbeat fails
      end;

      // Feature#614 Phase 2: Track files touched per session
      FilePath := AParams.GetValue<string>('target_file', '');
      if FilePath = '' then
        FilePath := AParams.GetValue<string>('file_path', '');
      if FilePath <> '' then
      begin
        try
          Qry := Ctx.CreateQuery(
            'UPDATE sessions SET files_touched = JSON_ARRAY_APPEND(' +
            '  COALESCE(files_touched, JSON_ARRAY()), ''$'', :fp) ' +
            'WHERE id = :sid AND ended_at IS NULL ' +
            '  AND (files_touched IS NULL OR NOT JSON_CONTAINS(files_touched, JSON_QUOTE(:fp2)))');
          try
            Qry.ParamByName('fp').AsWideString :=FilePath;
            Qry.ParamByName('fp2').AsWideString :=FilePath;
            Qry.ParamByName('sid').AsInteger := SessionId;
            Qry.ExecSQL;
          finally
            Qry.Free;
          end;
        except
          // Non-critical
        end;
      end;
    end;
  except
    // Bug#3357: Client-side validation rejections and not-found are EXPECTED
    // server behaviour — log at INFO, not WARNING. Only genuine server errors
    // (generic EMxError without a specific client-error subclass) stay WARN.
    on E: EMxValidation do
    begin
      ALogger.Log(mlInfo, 'Client validation: ' + E.Message);
      Result := MxErrorResponse(E.Code, E.Message);
    end;
    on E: EMxNotFound do
    begin
      ALogger.Log(mlInfo, 'Not found: ' + E.Message);
      Result := MxErrorResponse(E.Code, E.Message);
    end;
    on E: EMxError do
    begin
      if (E.Code = 'SEND_DENIED') or (E.Code = 'ACCESS_DENIED') then
      begin
        ALogger.Log(mlWarning, E.Code + ': ' + E.Message + DenialLogContext(Auth));
        Result := MxErrorResponse(E.Code, E.Message + DenialClientSuffix(Auth));
      end
      else
      begin
        ALogger.Log(mlWarning, E.Message);
        Result := MxErrorResponse(E.Code, E.Message);
      end;
    end;
    on E: EMxAccessDenied do
    begin
      // Access-denied remains WARN — could indicate probing/abuse.
      ALogger.Log(mlWarning, 'Access denied: ' + E.Message + DenialLogContext(Auth));
      Result := MxErrorResponse('ACCESS_DENIED', E.Message + DenialClientSuffix(Auth));
    end;
    on E: EFDDBEngineException do
    begin
      if E.Kind = ekUKViolated then
        ALogger.Log(mlWarning, 'Duplicate: ' + E.Message)
      else
        ALogger.Log(mlError, 'DB error: ' + E.Message);
      Result := MapDBError(E);
    end;
    on E: Exception do
    begin
      ALogger.Log(mlError, 'Unexpected: ' + E.Message);
      Result := MxErrorResponse('INTERNAL', 'Internal server error');
    end;
  end;
end;

function ToolResultJson(AValue: TJSONValue): string;
begin
  Result := AValue.ToJSON([TJSONAncestor.TJSONOutputOption.EncodeBelow32]);
end;

function StripCompactWrapper(AResponse: TJSONObject): string;
var
  StatusVal, DataVal, WarningsVal: TJSONValue;
  Warnings: TJSONArray;
  DataObj: TJSONObject;
  WrapObj: TJSONObject;
begin
  StatusVal := AResponse.GetValue('status');
  if (StatusVal = nil) or (StatusVal.Value <> 'ok') then
  begin
    Result := ToolResultJson(AResponse);
    Exit;
  end;

  DataVal := AResponse.GetValue('data');
  if DataVal = nil then
  begin
    Result := ToolResultJson(AResponse);
    Exit;
  end;

  WarningsVal := AResponse.GetValue('warnings');
  Warnings := nil;
  if (WarningsVal is TJSONArray) and (TJSONArray(WarningsVal).Count > 0) then
    Warnings := TJSONArray(WarningsVal);

  if Warnings = nil then
    Result := ToolResultJson(DataVal)
  else if DataVal is TJSONObject then
  begin
    DataObj := DataVal as TJSONObject;
    DataObj.AddPair('_w', Warnings.Clone as TJSONArray);
    Result := ToolResultJson(DataObj);
  end
  else
  begin
    WrapObj := TJSONObject.Create;
    try
      WrapObj.AddPair('results', DataVal.Clone as TJSONValue);
      WrapObj.AddPair('_w', Warnings.Clone as TJSONArray);
      Result := ToolResultJson(WrapObj);
    finally
      WrapObj.Free;
    end;
  end;
end;

{ TMxToolRegistry }

// Handler for mx_ai_batch_pending
function HandleAIBatchPending(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
begin
  Result := MxSuccessResponse(
    TMxAIBatchRunner.GetPendingWorkItems(AContext), 0);
end;

// Handler for mx_ai_batch_log — claude.exe self-reports results
function HandleAIBatchLog(const AParams: TJSONObject;
  AContext: IMxDbContext): TJSONObject;
var
  Qry: TFDQuery;
  JobType, Status, ErrorMsg, FieldName: string;
  DocId, ProjectId, TokensIn, TokensOut, DurationMs: Integer;
  Data: TJSONObject;
begin
  JobType := AParams.GetValue<string>('job_type', '');
  DocId := AParams.GetValue<Integer>('doc_id', 0);
  ProjectId := AParams.GetValue<Integer>('project_id', 0);
  Status := AParams.GetValue<string>('status', 'success');
  TokensIn := AParams.GetValue<Integer>('tokens_in', 0);
  TokensOut := AParams.GetValue<Integer>('tokens_out', 0);
  DurationMs := AParams.GetValue<Integer>('duration_ms', 0);
  ErrorMsg := AParams.GetValue<string>('error_msg', '');
  FieldName := AParams.GetValue<string>('field_name', '');

  if JobType = '' then
    raise EMxValidation.Create('Parameter "job_type" is required');
  if DocId = 0 then
    raise EMxValidation.Create('Parameter "doc_id" is required');

  Qry := AContext.CreateQuery(
    'INSERT INTO ai_batch_log ' +
    '(job_type, doc_id, project_id, field_name, model, ' +
    ' tokens_input, tokens_output, status, error_message, duration_ms) ' +
    'VALUES (:jtype, :doc, :proj, :field, ''claude-exe'', ' +
    ' :tok_in, :tok_out, :status, :err, :dur)');
  try
    Qry.ParamByName('jtype').AsWideString :=JobType;
    Qry.ParamByName('doc').AsInteger := DocId;
    Qry.ParamByName('proj').AsInteger := ProjectId;
    Qry.ParamByName('field').AsWideString :=FieldName;
    Qry.ParamByName('tok_in').AsInteger := TokensIn;
    Qry.ParamByName('tok_out').AsInteger := TokensOut;
    Qry.ParamByName('status').AsWideString :=Status;
    if ErrorMsg <> '' then
      Qry.ParamByName('err').AsWideString :=Copy(ErrorMsg, 1, 500)
    else
    begin
      Qry.ParamByName('err').DataType := ftString;
      Qry.ParamByName('err').Clear;
    end;
    Qry.ParamByName('dur').AsInteger := DurationMs;
    Qry.ExecSQL;
  finally
    Qry.Free;
  end;

  Data := TJSONObject.Create;
  Data.AddPair('logged', TJSONBool.Create(True));
  Data.AddPair('job_type', JobType);
  Data.AddPair('doc_id', TJSONNumber.Create(DocId));
  Result := MxSuccessResponse(Data);
end;

class procedure TMxToolRegistry.RegisterAll(ARegistry: TMxMcpRegistry);
begin
  // ReadsOnly / Writes(destructive, idempotent, openWorld) = MCP annotations
  // (FR#24614), taken from what each handler does. Access logging and read
  // counters do not make a tool a writer (same rule as "safe" in RFC 9110 9.2.1).
  // In doubt: Writes(True, False).
  // ---- READ TOOLS ----
  ARegistry
    .Add('mx_ping', HandlePing)
    .ReadsOnly
    .Desc('Server status, DB connection, version');

  ARegistry
    .Add('mx_briefing', HandleBriefing)
    .ReadsOnly
    .Desc('Project briefing with relevance-scored documents')
    .Param('project', mptString, True, 'Project slug')
    .Param('token_budget', mptInteger, False, 'Max tokens (def 1500)')
    .Param('doc_type', mptString, False, 'Filter by type')
    .Param('status', mptString, False, 'Filter by status')
    .Param('since', mptString, False, 'ISO timestamp — filter to changes after (Z/offset converted; no zone or YYYY-MM-DD = server-local)')
    .Param('session_id', mptInteger, False, 'Session ID');

  ARegistry
    .Add('mx_search', HandleSearch)
    .ReadsOnly
    .AlwaysLoad
    .Desc('Full-text search across documents. Also replaces mx_list_notes (use doc_type+tag filter).')
    .Param('query', mptString, False, 'Search query (optional when using project/doc_type/tag/status/since filters; project alone lists everything in it)')
    .Param('scope', mptString, False, 'project or all (def all)')
    .Param('project', mptString, False, 'Project slug')
    .Param('doc_type', mptString, False, 'Filter by type (comma-sep): ' + AllowedDocTypesList)  // GH#17 SSoT
    .Param('tag', mptString, False, 'Filter by tag')
    .Param('status', mptString, False, 'Filter by status (e.g. active, archived)')
    .Param('since', mptString, False, 'ISO 8601 cutoff — only docs with updated_at >= since (Z/offset converted; no zone or YYYY-MM-DD = server-local)')
    .Param('token_budget', mptInteger, False, 'Max tokens (def 1500)')
    .Param('include_content', mptBoolean, False, 'Include content if <=3 results')
    .Param('include_details', mptBoolean, False, 'Include content+relations if <=5 results')
    .Param('limit', mptInteger, False, 'Max results 1-50 (def 10)')
    .Param('session_id', mptInteger, False, 'Session ID');

  ARegistry
    .Add('mx_detail', HandleDetail)
    .ReadsOnly
    .AlwaysLoad
    .Desc('Full document content (L3) with tags and relations')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('max_content_tokens', mptInteger, False, 'Truncate content at N tokens (def 600, 0=unlimited)')
    .Param('session_id', mptInteger, False, 'Session ID');

  ARegistry
    .Add('mx_batch_detail', HandleBatchDetail)
    .ReadsOnly
    .Desc('Multiple documents in one call (max 10)')
    .Param('doc_ids', mptArray, True, 'Array of document IDs')
    .Param('level', mptString, False, 'Detail level: full (default) or summary (no content)')
    .Param('session_id', mptInteger, False, 'Session ID');

  ARegistry
    .Add('mx_doc_revisions', HandleDocRevisions)
    .ReadsOnly
    .Desc('List revisions of a document from doc_revisions (previews only). ACL: dev must have read access to document project.')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('limit', mptInteger, False, 'Max revisions 1-100 (def 20)')
    .Param('session_id', mptInteger, False, 'Session ID');

  ARegistry
    .Add('mx_get_revision', HandleGetRevision)
    .ReadsOnly
    .Desc('Fetch full body of a specific revision. ACL: dev must have read access to document project.')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('revision', mptInteger, True, 'Revision number (1-based)')
    .Param('session_id', mptInteger, False, 'Session ID');

  // ---- WRITE TOOLS ----
  ARegistry
    .Add('mx_init_project', HandleInitProject)
    .Writes(True, True)
    .Desc('Register a new project')
    .Param('slug', mptString, True, 'Project slug (a-z, 0-9, hyphens)')
    .Param('project_name', mptString, True, 'Project name')
    .Param('path', mptString, False, 'Local path')
    .Param('svn_url', mptString, False, 'SVN URL');

  ARegistry
    .Add('mx_archive_project', HandleArchiveProject)
    .Writes(True, True)
    .Desc('Soft-archive a project (is_active=0, documents preserved, hidden from listings/search) or restore it. Reversible; no hard delete. ACL: admin only.')
    .Param('project', mptString, True, 'Project slug')
    .Param('confirm', mptString, True, 'Must exactly match the project slug (typo guard)')
    .Param('restore', mptBoolean, False, 'true = reactivate an archived project (def false)');

  ARegistry
    .Add('mx_create_doc', HandleCreateDoc)
    .Writes(False, False)
    .Desc('Create a new document with initial revision. Also replaces mx_create_note.')
    .Param('project', mptString, True, 'Project slug')
    .Param('doc_type', mptString, True, 'Type: ' + AllowedDocTypesList +  // GH#11/#17 SSoT, no drift
      '. Min body 50 chars for: plan, spec, decision, note, todo, session_note, lesson, bugreport, feature_request, workflow_log')
    .Param('title', mptString, True, 'Title')
    .Param('content', mptString, False, 'Content (markdown). Alias: body')
    .Param('body', mptString, False, 'Alias for content (for mx_create_note compat)')
    .Param('summary_l1', mptString, False, 'One-line summary')
    .Param('summary_l2', mptString, False, 'Detailed summary')
    .Param('status', mptString, False, 'Status (def: draft)')
    .Param('tags', mptArray, False, 'Tags to add after creation')
    .Param('lesson_data', mptString, False, 'JSON with lesson fields (for doc_type=lesson)');

  ARegistry
    .Add('mx_update_doc', HandleUpdateDoc)
    .Writes(True, False)
    .Desc('Update a document (with optimistic locking and revision tracking)')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('title', mptString, False, 'New title')
    .Param('content', mptString, False, 'New content REPLACES body (triggers revision). Use append_content to grow the body instead. Threshold 50% shrink. Bypass: change_reason contains truncate|rewrite|restructure|shrink|delete|remove|condense|compact|summarize|prune|finalize|archive (case-insensitive).')
    .Param('append_content', mptString, False, 'Append to existing body with a blank-line separator (triggers revision). Mutually exclusive with content/replace_old. Bug#3018 safe-append path.')
    .Param('replace_old', mptString, False, 'Surgical partial edit: exact text to replace (must match exactly once, incl. whitespace). Mutually exclusive with content/append_content. GH#14.')
    .Param('replace_new', mptString, False, 'Replacement text for replace_old (empty = delete the fragment)')
    .Param('status', mptString, False, 'draft, active, archived, superseded')
    .Param('doc_type', mptString, False, 'Change type')
    .Param('summary_l1', mptString, False, 'Updated L1 summary')
    .Param('summary_l2', mptString, False, 'Updated L2 summary')
    .Param('change_reason', mptString, False, 'Reason (stored in revision)')
    .Param('changed_by', mptString, False, 'Author (def: mcp)')
    .Param('expected_updated_at', mptString, False, 'Optimistic locking timestamp')
    .Param('verified', mptBoolean, False, 'Set confidence to 1.00')
    .Param('project', mptString, False, 'Move doc to project (slug)');

  ARegistry
    .Add('mx_delete_doc', HandleDeleteDoc)
    .Writes(True, True)
    .Desc('Soft-delete a document')
    .Param('doc_id', mptInteger, True, 'Document ID');

  ARegistry
    .Add('mx_add_tags', HandleAddTags)
    .Writes(False, True)
    .Desc('Add tags to a document')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('tags', mptArray, True, 'Tags to add');

  ARegistry
    .Add('mx_remove_tags', HandleRemoveTags)
    .Writes(True, True)
    .Desc('Remove tags from a document')
    .Param('doc_id', mptInteger, True, 'Document ID')
    .Param('tags', mptArray, True, 'Tags to remove');

  ARegistry
    .Add('mx_add_relation', HandleAddRelation)
    .Writes(False, True)
    .Desc('Create a relation between documents')
    .Param('source_doc_id', mptInteger, True, 'Source doc ID')
    .Param('target_doc_id', mptInteger, True, 'Target doc ID')
    .Param('relation_type', mptString, True, 'Type: leads_to, implements, contradicts, depends_on, supersedes, references, caused_by, rejected_in_favor_of, assumes, review-on, promoted_from');

  ARegistry
    .Add('mx_remove_relation', HandleRemoveRelation)
    .Writes(True, True)
    .Desc('Remove a document relation')
    .Param('relation_id', mptInteger, True, 'Relation ID (returned by mx_add_relation and in mx_detail relations[])');

  // mx_next_adr_number removed (B6.6) — auto-number in mx_create_doc for doc_type=decision

  ARegistry
    .Add('mx_batch_create', HandleBatchCreate)
    .Writes(False, False)
    .Desc('Batch-create documents (single transaction). Item fields: project, doc_type, title, content, status (def: draft), tags[]')
    .Param('items', mptString, True, 'JSON array of doc objects');

  ARegistry
    .Add('mx_batch_update', HandleBatchUpdate)
    .Writes(True, False)
    .Desc('Batch-update documents (single transaction). Item fields: doc_id (req), content, status, summary_l1, summary_l2, change_reason, changed_by. Summaries are preserved if not given.')
    .Param('items', mptString, True, 'JSON array of update objects');

  // ---- SESSION TOOLS ----
  ARegistry
    .Add('mx_session_start', HandleSessionStart)
    .Writes(False, False)
    .AlwaysLoad
    .Desc('Start session — returns briefing+workflows+notes in one call')
    .Param('project', mptString, True, 'Project slug')
    .Param('include_briefing', mptBoolean, False, 'Include doc_type_counts+recent+workflows (def true)')
    .Param('include_notes', mptBoolean, False, 'Include notes/bugreports/feature_requests with tags (def false)')
    .Param('since', mptString, False, 'ISO timestamp — only return changes after this time, adds unchanged_count (Z/offset converted; no zone or YYYY-MM-DD = server-local). Response carries server_now_utc + server_now_local: all other timestamps are DB-local without zone')
    .Param('setup_version', mptString, False, 'Client setup version from ~/.claude/setup-version.json (Spec#1302)');

  // mx_session_save removed (B6.3) — session end handled by mxSave skill

  ARegistry
    .Add('mx_session_delta', HandleSessionDelta)
    .ReadsOnly
    .Desc('Docs changed since session boundary (metadata only — no summary/content)')
    .Param('project', mptString, True, 'Project slug')
    .Param('session_id', mptInteger, False, 'Caller session ID — uses its started_at as cutoff')
    .Param('since', mptString, False, 'Explicit ISO 8601 cutoff (overrides session_id; Z/offset converted; no zone or YYYY-MM-DD = server-local)')
    .Param('limit', mptInteger, False, 'Max rows 1-200 (def 50)');

  ARegistry
    .Add('mx_fetch', HandleFetch)
    .Writes(True, False, True)
    .Desc('HTTP GET/POST filtered by [Fetch] AllowedCallers (caller whitelist, not URL whitelist). Body capped at 50 KB. Header whitelist enforced.')
    .Param('url', mptString, True, 'Full URL (http/https only)')
    .Param('caller_id', mptString, True, 'Self-declared caller identity, must be in [Fetch] AllowedCallers INI list')
    .Param('method', mptString, False, 'GET (def) or POST')
    .Param('body', mptString, False, 'JSON-encoded body string for POST')
    .Param('headers', mptString, False, 'JSON-encoded headers dict. Whitelist: Authorization, X-MXSA-Key, X-API-Key, Content-Type, Accept')
    .Param('timeout_ms', mptInteger, False, 'Request timeout 1000-60000 (def 10000)')
    .Param('follow_redirects', mptBoolean, False, 'Follow same-host 3xx, max 3 hops (def true)')
    .Param('session_id', mptInteger, False, 'Session ID for rate-limit bucket');

  // ---- REVIEW NOTE TOOLS (FR#2936 M2.4) ----
  // mx_create_note re-added for review-comment scope (alComment ACL floor,
  // tag-whitelist review-*, hybrid parent-relation, body soft/hard limits,
  // depth recursion-guard). General note creation stays in mx_create_doc.
  ARegistry
    .Add('mx_create_note', HandleCreateNote)
    .Writes(False, False)
    .Desc('REVIEW-COMMENTS ONLY. Short inline review feedback on existing docs (max 8000 chars hard / 2000 soft, requires review-* tag + parent_doc_id, depth limit 10). NOT for impl-logs / session-notes / specs / plans — use mx_create_doc(doc_type=note) instead (no size limit). alComment ACL floor.')
    .Param('project', mptString, True, 'Project slug')
    .Param('parent_doc_id', mptInteger, True, 'Parent document (spec/plan/decision/note) the review attaches to — must be same project')
    .Param('title', mptString, True, 'Note title')
    .Param('body', mptString, True, 'Note body (markdown). Alias: content')
    .Param('tags', mptArray, True, 'Array of tags (strings); MUST include one of review-comment, review-question, review-approval, review-block');

  // FR#2936/Plan#3266 M2.5 — Edit-Window for review-notes:
  //   age > 24h        -> rejected (note_locked, hard-lock)
  //   admin            -> may edit any note within 24h (moderation window)
  //   author + age<=60min -> may edit own note
  //   else             -> rejected (edit_window_expired, suggest mx_create_note reply)
  ARegistry
    .Add('mx_update_note', HandleUpdateNote)
    .Writes(True, False)
    .Desc('REVIEW-COMMENTS ONLY. Update a review-note within Edit-Window (60min author / 24h admin / 24h hard-lock; body max 8000 chars hard / 2000 soft). NOT for impl-logs / session-notes / specs — for larger or non-review content use mx_create_doc(doc_type=note) instead (no size limit). doc_type=note only. Allowed fields: title, body/content, tags. Each edit creates a doc_revisions row.')
    .Param('doc_id', mptInteger, True, 'ID of the note to update')
    .Param('title', mptString, False, 'New title (optional)')
    .Param('body', mptString, False, 'New body (optional). Alias: content')
    .Param('content', mptString, False, 'Alias for body')
    .Param('tags', mptArray, False, 'Replace tag set (optional); when provided MUST include one of review-comment, review-question, review-approval, review-block');

  // mx_list_notes removed (B6.2) — use mx_search with doc_type+tag filter

  // ---- KEY SELF-REVOKE (FR#2936 M3.6b) ----
  // Self-revoke only — admins use /admin/api/keys/:id/revoke (forensic IP+UA).
  ARegistry
    .Add('mx_key_revoke', HandleKeyRevoke)
    .Writes(True, True)
    .Desc('Revoke your own API key (self-service). Omit key_id to revoke the current session key. Admin cross-dev revocation goes through the admin-UI endpoint.')
    .Param('key_id', mptInteger, False, 'Target key ID (must be owned by caller); omit to revoke current auth key')
    .Param('reason', mptString, False, 'Free-text revocation reason (max 255 chars)');

  // ---- ENV TOOLS ----
  ARegistry
    .Add('mx_set_env', HandleSetEnv)
    .Writes(True, True)
    .Desc('Set env value by key')
    .Param('key', mptString, True, 'Key name')
    .Param('env_value', mptString, True, 'Value')
    .Param('project', mptString, False, 'Project slug (def: _global)');

  ARegistry
    .Add('mx_get_env', HandleGetEnv)
    .ReadsOnly
    .Desc('Get env value by key. Without key: key names only (has_value, value_length), never values')
    .Param('key', mptString, False, 'Key to look up (required to receive a value)')
    .Param('project', mptString, False, 'Project slug (list: this project + _global; omitted: all projects)');

  ARegistry
    .Add('mx_delete_env', HandleDeleteEnv)
    .Writes(True, True)
    .Desc('Delete an env value')
    .Param('key', mptString, True, 'Key to delete')
    .Param('project', mptString, False, 'Project slug');

  // mx_refresh_summaries removed (B6.5) — server-autonomous batch job

  // ---- MIGRATE TOOLS ----
  ARegistry
    .Add('mx_migrate_project', HandleMigrateProject)
    .Writes(False, True)
    .Desc('Import docs/*.md into knowledge DB')
    .Param('project', mptString, True, 'Project slug')
    .Param('path', mptString, True, 'Path to docs/ (forward slashes)');

  // ---- ONBOARD TOOLS ----
  ARegistry
    .Add('mx_onboard_developer', HandleOnboardDeveloper)
    .ReadsOnly
    .Desc('Developer onboarding info (projects, skills, proxy)')
    .Param('scope', mptString, False, 'Filter: all (default), skills, reference, hooks, proxy, projects, mx_rules')
    .Param('skill_name', mptString, False, 'Return only this skill (e.g. mxSetup)');

  // ---- TRACE TOOLS ----
  ARegistry
    .Add('mx_decision_trace', HandleDecisionTrace)
    .ReadsOnly
    .Desc('Traverse decision chains (BFS)')
    .Param('doc_id', mptInteger, True, 'Decision doc ID')
    .Param('max_depth', mptInteger, False, 'Max depth (def 5, max 10)');

  // ---- PROJECT RELATION TOOLS ----
  ARegistry
    .Add('mx_add_project_relation', HandleAddProjectRelation)
    .Writes(False, True)
    .Desc('Create a project relation')
    .Param('source_project', mptString, True, 'Source slug')
    .Param('target_project', mptString, True, 'Target slug')
    .Param('relation_type', mptString, True, 'depends_on, related_to');

  ARegistry
    .Add('mx_remove_project_relation', HandleRemoveProjectRelation)
    .Writes(True, True)
    .Desc('Remove a project relation')
    .Param('source_project', mptString, True, 'Source slug')
    .Param('target_project', mptString, True, 'Target slug')
    .Param('relation_type', mptString, True, 'Type to remove');

  // ---- AGENT COMMUNICATION TOOLS ----
  ARegistry
    .Add('mx_agent_send', HandleAgentSend)
    .Writes(False, False)
    .Desc('Send message to another project agent, a specific developer, or one instance of a developer')
    .Param('project', mptString, True, 'Sender project slug')
    .Param('target_project', mptString, True, 'Target project slug')
    .Param('message_type', mptString, True, 'task, info, question, response, status, setup_report')
    .Param('payload', mptString, True, 'Message payload (JSON string, max 4000 chars hard limit - rejected above). Keep it a POINTER: soft limit ~1000 chars (warning) - line 1 = the point, then only file:line/doc-id/msg-id evidence. Longer detail -> mx_create_doc + ref_doc_id; never split into [1/2][2/2]')
    .Param('target_developer_id', mptInteger, False, 'Target developer ID (intra-project direct message; empty = broadcast to all devs)')
    .Param('target_client_key', mptString, False, 'Target INSTANCE: client key name from mx_agent_peers ("client_key_name", e.g. "MAC-M4"). Use when one developer runs several machines/clients in one project and the message is meant for exactly one of them - only that instance sees and can ack it. Empty = every instance of the target developer(s). Ambiguous names are rejected; add target_developer_id to disambiguate')
    .Param('ref_doc_id', mptInteger, False, 'Referenced document ID')
    .Param('priority', mptString, False, 'normal (def) or urgent')
    .Param('ttl_days', mptInteger, False, 'TTL in days (1-30, default 1)');

  ARegistry
    .Add('mx_agent_inbox', HandleAgentInbox)
    .Writes(True, True)
    .Desc('Get pending messages for a project (filtered by current developer and instance; messages addressed to another instance are not returned and cannot be acked)')
    .Param('project', mptString, True, 'Project slug')
    .Param('limit', mptInteger, False, 'Max messages (def 20, max 50)');

  ARegistry
    .Add('mx_agent_ack', HandleAgentAck)
    .Writes(True, True)
    .Desc('Acknowledge messages (mark read/archived)')
    .Param('project', mptString, True, 'Project slug (ownership check)')
    .Param('message_ids', mptArray, True, 'Array of message IDs')
    .Param('new_status', mptString, False, 'read (def) or archived');

  ARegistry
    .Add('mx_agent_peers', HandleAgentPeers)
    .ReadsOnly
    .Desc('Active peer sessions: cross-project (via relations), same-project (multi-dev), or all')
    .Param('project', mptString, True, 'Project slug')
    .Param('scope', mptString, False, 'cross (def, related projects) | same (same project) | all')
    .Param('recent_hours', mptInteger, False, 'Heartbeat window in hours (0=def=legacy 5min, 1..168=h)')
    .Param('session_id', mptInteger, False, 'Own session ID for file-overlap detection (optional)');

  // ---- SKILL EVOLUTION TOOLS ----
  ARegistry
    .Add('mx_skill_manage', HandleSkillManage)
    .Writes(True, False)
    .Desc('Unified skill management: record findings, tune rules, rollback params, delete skill data')
    .Param('action', mptString, True, 'record_finding, tune, rollback, delete_skill')
    .Param('skill', mptString, True, 'Skill name (e.g. mxBugChecker)')
    .Param('project', mptString, False, 'Project slug (required for record_finding, tune, rollback)')
    // record_finding params:
    .Param('rule_id', mptString, False, 'Rule identifier (record_finding)')
    .Param('severity', mptString, False, 'info, warning, error, critical (record_finding)')
    .Param('title', mptString, False, 'Short finding description (record_finding)')
    .Param('details', mptString, False, 'Full finding details (record_finding)')
    .Param('file_path', mptString, False, 'Affected file (record_finding)')
    .Param('line_number', mptInteger, False, 'Line number (record_finding)')
    .Param('context_hash', mptString, False, 'Hash for dedup (record_finding)')
    // tune params:
    .Param('auto_apply', mptBoolean, False, 'Apply proposals (tune, def false)')
    .Param('rule_name', mptString, False, 'Target rule (tune+rollback)')
    .Param('tune_action', mptString, False, 'enable, disable, promote, downgrade (tune, requires rule_name)')
    // rollback params:
    .Param('param_key', mptString, False, 'Parameter key (rollback)');

  ARegistry
    .Add('mx_skill_feedback', HandleSkillFeedback)
    .Writes(True, True)
    .Desc('Submit user reaction to a skill finding. Single mode: finding_uid required. Batch mode: project instead of finding_uid to dismiss all pending findings')
    .Param('finding_uid', mptString, False, 'Finding UID (single mode)')
    .Param('project', mptString, False, 'Project slug (batch mode: dismiss all pending)')
    .Param('reaction', mptString, True, 'confirmed, dismissed, false_positive');

  ARegistry
    .Add('mx_skill_metrics', HandleSkillMetrics)
    .ReadsOnly
    .Desc('Get precision/FP-rate metrics per skill and rule')
    .Param('skill', mptString, True, 'Skill name (e.g. mxBugChecker)')
    .Param('project', mptString, True, 'Project slug')
    .Param('rule_id', mptString, False, 'Filter by specific rule')
    .Param('days', mptInteger, False, 'Lookback days (def 90)');

  ARegistry
    .Add('mx_skill_findings_list', HandleSkillFindingsList)
    .ReadsOnly
    .Desc('List individual skill findings with details. Filter by skill, rule, status.')
    .Param('project', mptString, True, 'Project slug')
    .Param('skill', mptString, False, 'Filter by skill name (e.g. mxBugChecker)')
    .Param('rule_id', mptString, False, 'Filter by rule (e.g. logik, security)')
    .Param('status', mptString, False, 'Filter: pending, confirmed, dismissed, false_positive (def: all)')
    .Param('limit', mptInteger, False, 'Max results (def 50, max 200)');

  // ---- RECALL (Institutional Memory, Spec#1198) ----
  ARegistry
    .Add('mx_recall', HandleRecall)
    .Writes(False, False)
    .Desc('Recall relevant project knowledge (lessons, findings, pitfalls) before acting. Returns prioritized context with gate level.')
    .Param('query', mptString, False, 'Search query: filename, function name, pattern or free text')
    .Param('project', mptString, True, 'Project slug')
    .Param('scope', mptString, False, 'project (def), shared-domain, global')
    .Param('intent', mptString, False, 'implement, debug, review, design, migrate, general (def)')
    .Param('session_id', mptInteger, False, 'Session ID')
    .Param('target_file', mptString, False, 'File being worked on');

  ARegistry
    .Add('mx_recall_outcome', HandleRecallOutcome)
    .Writes(True, False)
    .Desc('Update outcome of a recall invocation (B6.7)')
    .Param('recall_id', mptInteger, True, 'Recall log ID')
    .Param('outcome', mptString, True, 'shown, acknowledged, edited_after_recall, applied, candidate_success, no_edit_followed, overridden, potential_violation, violation')
    .Param('reason', mptString, False, 'Override reason or context');

  // ---- GRAPH TOOLS ----
  ARegistry
    .Add('mx_graph_link', HandleGraphLink)
    .Writes(False, True)
    .Desc('Create/find graph nodes and link them with a typed edge')
    .Param('project', mptString, True, 'Project slug')
    .Param('source_type', mptString, True, 'Node type: file, function, pattern, lesson, doc, module')
    .Param('source_name', mptString, True, 'Node name (e.g. file path, function name)')
    .Param('target_type', mptString, True, 'Node type')
    .Param('target_name', mptString, True, 'Node name')
    .Param('edge_type', mptString, True, 'Edge type: references, caused_by, fixes, contradicts, applies_to, calls, imports')
    .Param('weight', mptNumber, False, 'Edge weight 0.0-10.0 (def 1.0)');

  ARegistry
    .Add('mx_graph_query', HandleGraphQuery)
    .ReadsOnly
    .Desc('Query knowledge graph: find nodes and traverse edges')
    .Param('project', mptString, True, 'Project slug')
    .Param('node_type', mptString, False, 'Filter by node type')
    .Param('node_name', mptString, False, 'Find node by name')
    .Param('doc_id', mptInteger, False, 'Find nodes linked to document')
    .Param('depth', mptInteger, False, 'Traversal depth 1-3 (def 1)')
    .Param('edge_type', mptString, False, 'Filter edges by type')
    .Param('direction', mptString, False, 'outgoing, incoming, both (def both)');

  // ---- AI BATCH TOOLS ----
  ARegistry
    .Add('mx_ai_batch_pending', HandleAIBatchPending)
    .ReadsOnly
    .Desc('Get pending AI work items (docs without summaries/tags)');

  ARegistry
    .Add('mx_ai_batch_log', HandleAIBatchLog)
    .Writes(False, False)
    .Desc('Log AI batch job result (called by claude.exe after processing each doc)')
    .Param('job_type', mptString, True, 'summary, tagging, health_auto_notes, etc.')
    .Param('doc_id', mptInteger, True, 'Processed document ID')
    .Param('project_id', mptInteger, False, 'Project ID (0 if unknown)')
    .Param('field_name', mptString, False, 'Changed field (e.g. summary_l1)')
    .Param('status', mptString, False, 'success or error (def: success)')
    .Param('tokens_in', mptInteger, False, 'Input tokens used')
    .Param('tokens_out', mptInteger, False, 'Output tokens used')
    .Param('duration_ms', mptInteger, False, 'Processing time in ms')
    .Param('error_msg', mptString, False, 'Error message if status=error');
end;

end.
