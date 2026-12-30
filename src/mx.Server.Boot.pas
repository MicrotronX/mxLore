unit mx.Server.Boot;

interface

uses
  System.SysUtils, System.Classes, System.SyncObjs, System.JSON,
  {$IFDEF MSWINDOWS} Winapi.Windows, {$ENDIF}
  mx.Types, mx.Config, mx.Log, mx.Data.Pool, mx.Auth,
  mx.MCP.Schema, mx.MCP.Server, mx.Tool.Registry, mx.Admin.Server,
  mx.Server.Host, mx.Intelligence.Prefetch, mx.Intelligence.AIBatch,
  mx.Intelligence.Embedding, mx.Intelligence.HybridSearch;

type
  TMxServerBoot = class
  private
    FConfig: TMxConfig;
    FLogger: IMxLogger;
    FPool: TMxConnectionPool;
    FAuth: TMxAuthManager;
    FRegistry: TMxMcpRegistry;
    FMcpServer: TMxMcpServer;
    FEventBus: IMxEventBus;
    FAdminServer: TMxAdminServer;
    FShutdownEvent: TEvent;
    FHost: IMxServerHost;
    FConsoleHandlerRegistered: Boolean;
    FAIBatch: TMxAIBatchRunner;
    procedure EnsureDatabase;
    procedure RunAutoSchema;
    procedure RunDiagnostics;
    procedure RunAutoCleanup;
    procedure RunAutoBackup;
    procedure RunKeyExpiryWarningCadence;
    procedure SetupServer;
    procedure SetupShutdownHandler;
  public
    constructor Create(const AConfigPath: string; AHost: IMxServerHost = nil);
    destructor Destroy; override;
    procedure Start;
    procedure Stop;
    procedure Run;
    property Logger: IMxLogger read FLogger;
  end;

implementation

uses
  System.IOUtils, System.DateUtils, System.Types, System.RegularExpressions,
  FireDAC.Comp.Client, FireDAC.Phys.MySQL,
  mx.Admin.Api.Global, mx.Tool.Fetch, mx.Logic.SelfUpdate, mx.Logic.AccessWrite;

var
  GShutdownEvent: TEvent = nil;

{$IFDEF MSWINDOWS}
function ConsoleCtrlHandler(CtrlType: DWORD): BOOL; stdcall;
begin
  Result := False;
  case CtrlType of
    CTRL_C_EVENT,
    CTRL_CLOSE_EVENT,
    CTRL_SHUTDOWN_EVENT:
    begin
      if Assigned(GShutdownEvent) then
        GShutdownEvent.SetEvent;
      Result := True;
    end;
  end;
end;
{$ENDIF}

{ TMxServerBoot }

constructor TMxServerBoot.Create(const AConfigPath: string; AHost: IMxServerHost);
var
  BasePath, IniPath: string;
  Defaults: TStringList;
begin
  inherited Create;
  FConsoleHandlerRegistered := False;

  // Host-Abstraktion (Console als Default)
  if Assigned(AHost) then
    FHost := AHost
  else
    FHost := TMxConsoleHost.Create;

  // 0. Auto-Bootstrap: ensure directories exist
  BasePath := ExtractFilePath(ParamStr(0));
  ForceDirectories(BasePath + 'logs');

  // Generate default INI if missing
  IniPath := AConfigPath;
  if not FileExists(IniPath) then
  begin
    Defaults := TStringList.Create;
    try
      Defaults.Add('; mxLore MCP Server — Configuration');
      Defaults.Add('; Generated on first start. Please adjust and restart.');
      Defaults.Add(';');
      Defaults.Add('; Quick-Start: set Password and run mxLoreMCP.exe');
      Defaults.Add('; Full docs: https://www.mxlore.dev');
      Defaults.Add('');
      Defaults.Add('[Database]');
      Defaults.Add('Host=localhost');
      Defaults.Add('Port=3306');
      Defaults.Add('Database=mxai_knowledge');
      Defaults.Add('; Username: dedicated user, never root. Create it once as DB admin:');
      Defaults.Add(';   CREATE USER ''mxlore''@''localhost'' IDENTIFIED BY ''<pw>'';');
      Defaults.Add(';   GRANT ALL PRIVILEGES ON mxai_knowledge.* TO ''mxlore''@''localhost'';');
      Defaults.Add('Username=mxlore');
      Defaults.Add('; Password: plain text (simplest setup)');
      Defaults.Add('Password=');
      Defaults.Add('; PasswordEnc: XOR-obfuscated (optional, run: mxLoreMCP.exe --encrypt "pw")');
      Defaults.Add(';PasswordEnc=');
      Defaults.Add('; VendorHome: path to MariaDB (auto-detected from registry/common paths)');
      Defaults.Add('; Only set if auto-detection fails.');
      Defaults.Add(';VendorHome=');
      Defaults.Add('');
      Defaults.Add('[Server]');
      Defaults.Add('; 127.0.0.1 = localhost only. Change to 0.0.0.0 for LAN access.');
      Defaults.Add('BindAddress=127.0.0.1');
      Defaults.Add('Port=8080');
      Defaults.Add('MaxConnections=10');
      Defaults.Add('; SelfSlug: this server''s project name in the DB (auto-created on boot)');
      Defaults.Add('SelfSlug=mxLore');
      Defaults.Add('; MinProxyVersion: oldest accepted mxMCPProxy (e.g. 1.0.10). Empty = no check.');
      Defaults.Add('MinProxyVersion=');
      Defaults.Add('; Enforce: 1 = reject device mismatch / old proxy. 0 = log only.');
      Defaults.Add('Enforce=0');
      Defaults.Add('');
      Defaults.Add('[Limits]');
      Defaults.Add('SessionTimeoutMinutes=480');
      Defaults.Add('');
      Defaults.Add('[Security]');
      Defaults.Add('; off = no ACL, audit = log violations, enforce = block unauthorized');
      Defaults.Add('developer_acl_mode=enforce');
      Defaults.Add('');
      Defaults.Add('[Admin]');
      Defaults.Add('; Admin UI port (0 = disabled). Open http://localhost:<port> to manage.');
      Defaults.Add('admin_port=8081');
      Defaults.Add('; AdminBindAddress: 127.0.0.1 = localhost only (default). 0.0.0.0 = all interfaces.');
      Defaults.Add('AdminBindAddress=127.0.0.1');
      Defaults.Add('');
      Defaults.Add('[Logging]');
      Defaults.Add('LogFile=logs\mxLoreMCP.log');
      Defaults.Add('LogLevel=INFO');
      Defaults.SaveToFile(IniPath, TEncoding.UTF8);
    finally
      Defaults.Free;
    end;
    // Log to file (works in all modes: console, GUI, service)
    var Msg := 'Config generated: ' + IniPath + sLineBreak +
               'Please set the database password in the INI file and restart.' + sLineBreak +
               'Docs: https://www.mxlore.dev';
    TFile.WriteAllText(BasePath + 'FIRST-START-README.txt', Msg, TEncoding.UTF8);
    // Console output only if not GUI/service
    if not FHost.IsGUIMode then
    begin
      WriteLn('Config generated: ', IniPath);
      WriteLn('Please set database password and restart.');
    end;
    raise Exception.Create('First start: INI generated. Set password and restart. See FIRST-START-README.txt');
  end;

  // 0. FormatSettings auf ISO setzen (FireDAC nutzt System-Locale fuer DateTime-Parsing)
  // MariaDB liefert DATETIME als "YYYY-MM-DD HH:MM:SS" — muss korrekt geparst werden
  FormatSettings.ShortDateFormat := 'yyyy-mm-dd';
  FormatSettings.DateSeparator := '-';
  FormatSettings.TimeSeparator := ':';
  FormatSettings.LongTimeFormat := 'hh:nn:ss';

  // 1. Configuration
  FConfig := TMxConfig.Create(AConfigPath);
  MXAI_SETUP_VERSION := FConfig.SetupVersion;
  MXAI_ADMIN_PORT := FConfig.AdminPort;
  // mx_fetch tool: cache allowlist from [Fetch] section (Build 85, ADR #2078)
  mx.Tool.Fetch.InitFetchConfig(FConfig);

  // Self-Update config: [SelfUpdate] section (FR #2242, Plan #2311 T2)
  MxSelfUpdate_LoadConfig(AConfigPath);

  // 2. Logger (ConsoleOutput=False im GUI-Modus — kein Console-Handle)
  FLogger := TStructuredLogger.Create(FConfig.LogFile, FConfig.LogLevel,
    not FHost.IsGUIMode);
  FLogger.Log(mlInfo, 'mxLoreMCP v' + MXAI_VERSION + ' (build ' +
    IntToStr(MXAI_BUILD) + ') starting');
  // Spec#17110 M1: read + log only, no rejection yet (M2 enforces)
  if FConfig.MinProxyVersion <> '' then
    FLogger.Log(mlInfo, '[Auth] MinProxyVersion=' + FConfig.MinProxyVersion +
      ' Enforce=' + BoolToStr(FConfig.EnforceDeviceBinding, True) + ' (log-only in this build)')
  else
    FLogger.Log(mlInfo, '[Auth] MinProxyVersion not set, Enforce=' +
      BoolToStr(FConfig.EnforceDeviceBinding, True) + ' (log-only in this build)');

  // Spec#24986: checksum of the skill bundle that belongs to SetupVersion.
  // Never pass on a broken value: clients then ask instead of failing.
  MXAI_SETUP_SHA256 := '';
  if FConfig.SetupSha256 <> '' then
  begin
    if not TRegEx.IsMatch(FConfig.SetupSha256, '\A[0-9A-Fa-f]{64}\z') then
      FLogger.Log(mlWarning, '[Setup] SetupSha256 ignored: not a SHA-256 (64 hex digits)')
    else if not TRegEx.IsMatch(MXAI_SETUP_VERSION, '\A[0-9]+(\.[0-9]+)*\z') then
      FLogger.Log(mlWarning, '[Setup] SetupSha256 ignored: SetupVersion is missing or invalid')
    else
      MXAI_SETUP_SHA256 := LowerCase(FConfig.SetupSha256);
  end;

  // 3. Database: auto-create if missing, then connect pool
  if SameText(FConfig.DBUsername, 'root') then
    FLogger.Log(mlWarning, 'DB user is root - use a dedicated user with rights ' +
      'on ' + FConfig.DBDatabase + ' only (see mxLoreMCP.ini comment)');
  FLogger.Log(mlDebug, 'DB connecting to ' + FConfig.DBHost + ':' +
    IntToStr(FConfig.DBPort) + '/' + FConfig.DBDatabase +
    ' as ' + FConfig.DBUsername +
    ' (pwd length: ' + IntToStr(Length(FConfig.DBPassword)) + ')');
  try
    // First: connect without database to check/create
    EnsureDatabase;
    // Then: connect pool to the actual database
    FPool := TMxConnectionPool.Create(FConfig);
  except
    on E: Exception do
    begin
      FLogger.Log(mlError, 'DB connection FAILED: ' + E.Message);
      FLogger.Log(mlError, 'Check mxLoreMCP.ini:');
      FLogger.Log(mlError, '  [Database] Host=' + FConfig.DBHost +
        ' Port=' + IntToStr(FConfig.DBPort) +
        ' Database=' + FConfig.DBDatabase +
        ' Username=' + FConfig.DBUsername);
      FLogger.Log(mlError, '  VendorHome=' + FConfig.VendorHome +
        ' (must contain libmariadb.dll)');
      raise;
    end;
  end;
  FLogger.Log(mlDebug, 'Database pool initialized');

  // 4. Auth manager
  FAuth := TMxAuthManager.Create(FPool, FLogger);

  // 5. Event bus (null implementation for Phase 1)
  FEventBus := TNullEventBus.Create;

  // 5b. Auto-schema: detect empty DB and run setup.sql
  RunAutoSchema;

  // 5b2. Auto-migrate: apply pending migrations (column detection)
  try
    var MigCtx := FPool.AcquireContext;
    try
      // sql/043: embedding VECTOR column
      var MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        'AND column_name = ''embedding''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: applying sql/043 (embedding VECTOR column)');
          var MigPath := ExtractFilePath(ParamStr(0)) + 'sql' + PathDelim +
            '043-embedding-vector.sql';
          if FileExists(MigPath) then
          begin
            // Direct DDL — no mysql CLI needed for simple ALTER/CREATE
            var DdlQry := MigCtx.CreateQuery(
              'ALTER TABLE documents ADD COLUMN embedding VECTOR(1536) DEFAULT NULL');
            try DdlQry.ExecSQL; finally DdlQry.Free; end;
            DdlQry := MigCtx.CreateQuery(
              'ALTER TABLE documents ADD COLUMN embedding_stale TINYINT(1) NOT NULL DEFAULT 1');
            try DdlQry.ExecSQL; finally DdlQry.Free; end;
            DdlQry := MigCtx.CreateQuery(
              'CREATE INDEX idx_embedding_stale ON documents (embedding_stale, doc_type)');
            try DdlQry.ExecSQL; finally DdlQry.Free; end;
            FLogger.Log(mlInfo, 'Auto-migrate: sql/043 columns + index applied');
            // Triggers via mysql CLI (DELIMITER not supported in FireDAC)
            FLogger.Log(mlInfo, 'Auto-migrate: triggers must be applied manually: ' +
              'mysql < sql/043-embedding-vector.sql');
          end
          else
            FLogger.Log(mlWarning, 'Auto-migrate: sql/043 file not found at ' + MigPath);
        end;
      finally
        MigQry.Free;
      end;

      // sql/044: tool_call_log table
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.tables ' +
        'WHERE table_schema = :db AND table_name = ''tool_call_log''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: creating tool_call_log table (sql/044)');
          var DdlQry := MigCtx.CreateQuery(
            'CREATE TABLE IF NOT EXISTS tool_call_log (' +
            '  id BIGINT NOT NULL AUTO_INCREMENT, ' +
            '  tool_name VARCHAR(50) NOT NULL, ' +
            '  session_id INT DEFAULT NULL, ' +
            '  developer_id INT DEFAULT NULL, ' +
            '  response_bytes INT NOT NULL DEFAULT 0, ' +
            '  latency_ms INT NOT NULL DEFAULT 0, ' +
            '  is_error TINYINT(1) NOT NULL DEFAULT 0, ' +
            '  error_code VARCHAR(30) DEFAULT NULL, ' +
            '  created_at DATETIME(3) DEFAULT CURRENT_TIMESTAMP(3), ' +
            '  PRIMARY KEY (id), ' +
            '  KEY idx_tcl_tool (tool_name), ' +
            '  KEY idx_tcl_session (session_id), ' +
            '  KEY idx_tcl_created (created_at), ' +
            '  KEY idx_tcl_tool_created (tool_name, created_at)' +
            ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: tool_call_log created');
        end;
      finally
        MigQry.Free;
      end;

      // v2.4.0: app_settings table (runtime-editable config via Admin-UI)
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.tables ' +
        'WHERE table_schema = :db AND table_name = ''app_settings''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: creating app_settings table (v2.4.0)');
          var DdlQry := MigCtx.CreateQuery(
            'CREATE TABLE IF NOT EXISTS app_settings (' +
            '  setting_key VARCHAR(100) NOT NULL PRIMARY KEY, ' +
            '  setting_value TEXT, ' +
            '  updated_by INT DEFAULT NULL, ' +
            '  updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP' +
            ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;

          // Seed default keys (empty values, admin configures via UI)
          var SeedQry := MigCtx.CreateQuery(
            'INSERT IGNORE INTO app_settings (setting_key, setting_value) VALUES ' +
            '(''connect.internal_host'', ''''), ' +
            '(''connect.external_mcp_url'', ''''), ' +
            '(''connect.external_admin_url'', ''''), ' +
            '(''connect.trusted_proxies'', ''127.0.0.1'')');
          try SeedQry.ExecSQL; finally SeedQry.Free; end;

          FLogger.Log(mlInfo, 'Auto-migrate: app_settings created + seeded');
        end;

        // Re-seed the trusted-proxy key on every boot when missing: installs
        // whose app_settings predates this key never received the row, and
        // without it X-Forwarded-For is ignored behind the proxy (BR#19105).
        begin
          var TrustedQry := MigCtx.CreateQuery(
            'INSERT IGNORE INTO app_settings (setting_key, setting_value) VALUES ' +
            '(''connect.trusted_proxies'', ''127.0.0.1'')');
          try TrustedQry.ExecSQL; finally TrustedQry.Free; end;
        end;
      finally
        MigQry.Free;
      end;

      // v2.4.0: invite_links table (team onboarding via time-limited tokens)
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.tables ' +
        'WHERE table_schema = :db AND table_name = ''invite_links''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: creating invite_links table (v2.4.0)');
          var DdlQry := MigCtx.CreateQuery(
            'CREATE TABLE IF NOT EXISTS invite_links (' +
            '  id INT NOT NULL AUTO_INCREMENT, ' +
            '  token VARCHAR(128) NOT NULL, ' +
            '  developer_id INT NOT NULL, ' +
            '  client_key_id INT NOT NULL, ' +
            '  mode VARCHAR(30) NOT NULL DEFAULT ''external'', ' +
            '  expires_at DATETIME NOT NULL, ' +
            '  first_viewed_at DATETIME DEFAULT NULL, ' +
            '  revoked_at DATETIME DEFAULT NULL, ' +
            '  revoked_by INT DEFAULT NULL, ' +
            '  consumer_ip VARCHAR(45) DEFAULT NULL, ' +
            '  created_by INT NOT NULL, ' +
            '  created_at DATETIME DEFAULT CURRENT_TIMESTAMP, ' +
            '  PRIMARY KEY (id), ' +
            '  UNIQUE KEY uq_invite_token (token), ' +
            '  KEY idx_invite_expires (expires_at), ' +
            '  KEY idx_invite_developer (developer_id), ' +
            '  CONSTRAINT fk_invite_developer FOREIGN KEY (developer_id) ' +
            '    REFERENCES developers(id) ON DELETE CASCADE, ' +
            '  CONSTRAINT fk_invite_client_key FOREIGN KEY (client_key_id) ' +
            '    REFERENCES client_keys(id) ON DELETE CASCADE, ' +
            '  CONSTRAINT fk_invite_created_by FOREIGN KEY (created_by) ' +
            '    REFERENCES developers(id), ' +
            '  CONSTRAINT fk_invite_revoked_by FOREIGN KEY (revoked_by) ' +
            '    REFERENCES developers(id) ON DELETE SET NULL' +
            ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: invite_links created');
        end;
      finally
        MigQry.Free;
      end;

      // v2.4.0 R4: Add columns for raw_api_key storage (Security Review ADR#1767)
      //   - raw_api_key_obfuscated: XOR-obfuscated via mxEncryptStaticString
      //   - confirmed_at: set by consumer via POST /api/invite/{token}/confirm
      // Idempotent: only ADD if missing (checked via information_schema)
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''invite_links'' ' +
        '  AND column_name = ''raw_api_key_obfuscated''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: adding raw_api_key_obfuscated + confirmed_at to invite_links');
          var AlterQry := MigCtx.CreateQuery(
            'ALTER TABLE invite_links ' +
            '  ADD COLUMN raw_api_key_obfuscated VARCHAR(256) DEFAULT NULL, ' +
            '  ADD COLUMN confirmed_at DATETIME DEFAULT NULL');
          try AlterQry.ExecSQL; finally AlterQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: invite_links columns added');
        end;
      finally
        MigQry.Free;
      end;

      // v2.4.0 R5 (Bugfix): token column was VARCHAR(64), but the security
      // review (ADR#1767) raised token entropy to 256 bits → 'inv_' + 64 hex
      // chars = 68 chars total. Idempotent widen to 128 to leave headroom.
      MigQry := MigCtx.CreateQuery(
        'SELECT character_maximum_length FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''invite_links'' ' +
        '  AND column_name = ''token''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if (not MigQry.IsEmpty) and
           (MigQry.FieldByName('character_maximum_length').AsInteger < 128) then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: widening invite_links.token to VARCHAR(128)');
          var AlterQry := MigCtx.CreateQuery(
            'ALTER TABLE invite_links MODIFY COLUMN token VARCHAR(128) NOT NULL');
          try AlterQry.ExecSQL; finally AlterQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: invite_links.token widened');
        end;
      finally
        MigQry.Free;
      end;
      // v2.4.0: developers.role column (team member role label)
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''developers'' ' +
        '  AND column_name = ''role''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: adding role column to developers');
          var AlterQry := MigCtx.CreateQuery(
            'ALTER TABLE developers ADD COLUMN role VARCHAR(50) DEFAULT NULL AFTER email');
          try AlterQry.ExecSQL; finally AlterQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: developers.role added');
        end;
      finally
        MigQry.Free;
      end;

      // sql/045: agent_messages.target_developer_id (Spec #1964, Feature #1875)
      // Adds per-developer targeting: NULL = broadcast, set = direct to dev.
      // Three independent guards (column / FK / index) for partial-migration
      // recovery — if one step fails, others still apply on next boot.

      // 1a. Column
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND column_name = ''target_developer_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/045 step 1 — ADD target_developer_id');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD COLUMN target_developer_id INT DEFAULT NULL AFTER target_project_id, ' +
            'ALGORITHM=INSTANT');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
        end;
      finally
        MigQry.Free;
      end;

      // 1b. Foreign key (LOCK=NONE is NOT supported by MariaDB for
      //     ON DELETE SET NULL — use default locking; agent_messages is
      //     small, brief metadata lock is acceptable).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND constraint_name = ''fk_am_target_dev''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/045 step 2 — ADD fk_am_target_dev');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD CONSTRAINT fk_am_target_dev FOREIGN KEY (target_developer_id) ' +
            '  REFERENCES developers(id) ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
        end;
      finally
        MigQry.Free;
      end;

      // 1c. Replace idx_am_inbox — detect via column count: old index has
      //     3 columns (target_project_id, status, created_at), new has 4
      //     (with target_developer_id added).
      MigQry := MigCtx.CreateQuery(
        'SELECT COUNT(*) AS col_count FROM information_schema.statistics ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND index_name = ''idx_am_inbox''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if (not MigQry.IsEmpty) and
           (MigQry.FieldByName('col_count').AsInteger <> 4) then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/045 step 3 — REPLACE idx_am_inbox');
          // Combined DROP+ADD in one ALTER: MariaDB needs to see both
          // operations atomically so the new index satisfies the FK
          // requirement on target_project_id (fk_am_target_project).
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'DROP INDEX idx_am_inbox, ' +
            'ADD INDEX idx_am_inbox ' +
            '  (target_project_id, target_developer_id, status, created_at)');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/045 step 3 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/046 step 1: FR#2936/ADR-3264/Plan#3266 M1.8 — developers.ui_login_enabled
      // BOOLEAN NOT NULL DEFAULT TRUE. Gates user-login flow in admin-UI
      // auth-layer per ADR-3264 Lock-Matrix.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''developers'' ' +
        '  AND column_name = ''ui_login_enabled''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/046 step 1 — ADD ui_login_enabled');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE developers ' +
            'ADD COLUMN ui_login_enabled BOOLEAN NOT NULL DEFAULT TRUE AFTER is_active');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/046 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/046 step 2: Legacy-data migration — access_level='write' -> 'read-write'.
      // Runs unconditionally (idempotent: UPDATE is no-op when no rows match).
      // Rationale: StringToAccessLevel in mx.Types.pas recognises 'read-write' but
      // NOT legacy 'write' — without this auto-UPDATE, devs with legacy rows get
      // silently default-denied (alNone) at runtime. Executing the ALTER alone is
      // insufficient; the data-migration must happen before access checks run.
      // Log row-count for audit trail.
      var Normalized := mx.Logic.AccessWrite.NormalizeLegacyWriteLevel(MigCtx);
      if Normalized > 0 then
        FLogger.Log(mlInfo, Format(
          'Auto-migrate: sql/046 step 2 — %d row(s) migrated from access_level=''write'' to ''read-write''',
          [Normalized]));

      // FR#2936/Plan#3266 M1.10 — Boot-Time Sanity-Check for access_level rows.
      // Warns (does not fail boot) if any developer_project_access row has a
      // non-canonical access_level value. The 4-level hierarchy expects
      // 'none'|'comment'|'read'|'read-write'; legacy 'write' should have been
      // rewritten to 'read-write' by any prior migration. Unknown values are
      // treated as alNone (default-deny) by StringToAccessLevel, but logging
      // them surfaces drift for manual cleanup.
      MigQry := MigCtx.CreateQuery(
        'SELECT COUNT(*) AS cnt FROM developer_project_access ' +
        'WHERE access_level NOT IN (''none'', ''comment'', ''read'', ''read-write'')');
      try
        MigQry.Open;
        if (not MigQry.IsEmpty) and (MigQry.FieldByName('cnt').AsInteger > 0) then
        begin
          FLogger.Log(mlWarning, Format(
            'SanityCheckAccessLevelRows: %d developer_project_access rows have non-canonical access_level ' +
            '(expected none|comment|read|read-write). Treated as alNone at runtime (default-deny). ' +
            'Run manual cleanup: UPDATE developer_project_access SET access_level=''read-write'' WHERE access_level=''write'';',
            [MigQry.FieldByName('cnt').AsInteger]));
        end;
      finally
        MigQry.Free;
      end;

      // FR#2936/Plan#3266 M1.11 — Pre-M1 Migration-Inventory (AC-24).
      // One-shot INFO log of access_level distribution at each boot so that
      // ADR-3264 rollout can be verified post-deploy without manual SQL.
      // Intentionally iterates rows + builds a single log line rather than
      // per-group lines to keep the log compact.
      MigQry := MigCtx.CreateQuery(
        'SELECT access_level, COUNT(*) AS cnt FROM developer_project_access ' +
        'GROUP BY access_level ORDER BY access_level');
      try
        MigQry.Open;
        if not MigQry.IsEmpty then
        begin
          var InventoryLine: string := 'ACL inventory: ';
          var FirstRow: Boolean := True;
          while not MigQry.Eof do
          begin
            if not FirstRow then
              InventoryLine := InventoryLine + ', ';
            InventoryLine := InventoryLine + Format('%s=%d',
              [MigQry.FieldByName('access_level').AsString,
               MigQry.FieldByName('cnt').AsInteger]);
            FirstRow := False;
            MigQry.Next;
          end;
          FLogger.Log(mlInfo, InventoryLine);
        end
        else
          FLogger.Log(mlInfo, 'ACL inventory: developer_project_access is empty');
      finally
        MigQry.Free;
      end;

      // sql/047 step 1: FR#2936/Plan#3266 M2.3 — Note-System Hybrid Parent-Relation.
      // Adds documents.root_parent_doc_id INT NULL + documents.depth SMALLINT NOT NULL
      // DEFAULT 0 + idx_documents_root_parent. Semantically relevant only for
      // doc_type='note' rows (recursion-guard in M2.6). Index speeds up thread-queries.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        '  AND column_name = ''root_parent_doc_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/047 step 1 — ADD root_parent_doc_id + depth + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE documents ' +
            'ADD COLUMN root_parent_doc_id INT NULL, ' +
            'ADD COLUMN depth SMALLINT NOT NULL DEFAULT 0');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX idx_documents_root_parent ON documents(root_parent_doc_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/047 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/048 step 1: FR#2936/Plan#3266 M2.5 prerequisite — documents.created_by_developer_id.
      // Real FK from documents to developers for unambiguous author-match in
      // mx_update_note Edit-Window logic. Legacy created_by VARCHAR stays.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        '  AND column_name = ''created_by_developer_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/048 step 1 — ADD created_by_developer_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE documents ' +
            'ADD COLUMN created_by_developer_id INT NULL AFTER created_by');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX idx_doc_created_by_dev ON documents(created_by_developer_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/048 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/048 step 2: ADD FK fk_doc_created_by_dev (separate check — FK has no IF NOT EXISTS).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        '  AND constraint_name = ''fk_doc_created_by_dev''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/048 step 2 — ADD fk_doc_created_by_dev');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE documents ' +
            'ADD CONSTRAINT fk_doc_created_by_dev ' +
            '  FOREIGN KEY (created_by_developer_id) REFERENCES developers(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/048 step 2 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/048 NO BACKFILL: legacy created_by VARCHAR is free-form caller-
      // supplied label, not authenticated identity. Name-matching against
      // developers.name or client_keys.name produces unreliable assignments.
      // Old docs stay created_by_developer_id IS NULL by design (going-forward
      // only). See FR#3307 for the eventual created_by VARCHAR phase-out.

      // sql/049 step 1: FR#2936/Plan#3266 M3 — developers.accept_agent_messages
      // BOOL DEFAULT TRUE (M3.2 inbox opt-out flag with admin-priority-override).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''developers'' ' +
        '  AND column_name = ''accept_agent_messages''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 1 — ADD developers.accept_agent_messages');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE developers ' +
            'ADD COLUMN accept_agent_messages TINYINT(1) NOT NULL DEFAULT 1 ' +
            'AFTER ui_login_enabled');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/049 step 2: client_keys lifecycle columns (M3.6 revocation +
      // M3.7 forensik trio + M3.4 warning-cadence dedupe).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''client_keys'' ' +
        '  AND column_name = ''revoked_at''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 2 — ADD client_keys revocation+forensik+warning columns');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE client_keys ' +
            'ADD COLUMN revoked_at DATETIME NULL AFTER expires_at, ' +
            'ADD COLUMN revoked_by INT NULL AFTER revoked_at, ' +
            'ADD COLUMN revoked_reason VARCHAR(255) NULL AFTER revoked_by, ' +
            'ADD COLUMN revoke_ip VARCHAR(45) NULL AFTER revoked_reason, ' +
            'ADD COLUMN revoke_user_agent VARCHAR(255) NULL AFTER revoke_ip, ' +
            'ADD COLUMN revoke_actor_type VARCHAR(20) NULL AFTER revoke_user_agent, ' +
            'ADD COLUMN last_warned_stage VARCHAR(8) NULL AFTER revoke_actor_type');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 2 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/049 step 3: FK fk_client_keys_revoked_by (separate — FK has no IF NOT EXISTS).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''client_keys'' ' +
        '  AND constraint_name = ''fk_client_keys_revoked_by''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 3 — ADD fk_client_keys_revoked_by');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE client_keys ' +
            'ADD CONSTRAINT fk_client_keys_revoked_by ' +
            '  FOREIGN KEY (revoked_by) REFERENCES developers(id) ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 3 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/049 step 4: M3.8 Bug#3199 belt+suspenders — partial UNIQUE on
      // active key_prefix via virtual column (NULL when revoked).
      // mxBugChecker WARN#1: pre-check for duplicate active prefixes BEFORE
      // adding the UNIQUE constraint — otherwise a half-applied state (column
      // added, constraint failed) leaves boot retrying every restart.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''client_keys'' ' +
        '  AND column_name = ''active_prefix''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          // Pre-check: any existing duplicate active prefixes?
          var DupCount: Integer := 0;
          var DupQry := MigCtx.CreateQuery(
            'SELECT COUNT(*) AS dup_groups FROM ( ' +
            '  SELECT key_prefix FROM client_keys ' +
            '  WHERE is_active = TRUE AND revoked_at IS NULL ' +
            '    AND key_prefix IS NOT NULL ' +
            '  GROUP BY key_prefix HAVING COUNT(*) > 1 ' +
            ') dups');
          try
            DupQry.Open;
            if not DupQry.IsEmpty then
              DupCount := DupQry.FieldByName('dup_groups').AsInteger;
          finally
            DupQry.Free;
          end;

          if DupCount > 0 then
          begin
            FLogger.Log(mlWarning, Format(
              'Auto-migrate: sql/049 step 4 SKIPPED — %d duplicate active key_prefix group(s) detected; ' +
              'admin must manually revoke colliding keys before re-running migration. ' +
              'Bug#3199 belt+suspenders deferred until data is clean.', [DupCount]));
          end
          else
          begin
            FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 4 — ADD active_prefix virtual + uq_active_key_prefix');
            var DdlQry := MigCtx.CreateQuery(
              'ALTER TABLE client_keys ' +
              'ADD COLUMN active_prefix VARCHAR(12) ' +
              '  AS (IF(revoked_at IS NULL, key_prefix, NULL)) VIRTUAL');
            try DdlQry.ExecSQL; finally DdlQry.Free; end;
            var IdxQry := MigCtx.CreateQuery(
              'ALTER TABLE client_keys ' +
              'ADD UNIQUE KEY uq_active_key_prefix (active_prefix)');
            try IdxQry.ExecSQL; finally IdxQry.Free; end;
            FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 4 done');
          end;
        end;
      finally
        MigQry.Free;
      end;

      // sql/049 step 5: M3.11 tool_call_log.auth_reason VARCHAR(32) NULL.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''tool_call_log'' ' +
        '  AND column_name = ''auth_reason''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 5 — ADD tool_call_log.auth_reason');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE tool_call_log ' +
            'ADD COLUMN auth_reason VARCHAR(32) NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/049 step 5 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/050 step 1: agent_messages.sender_client_key_id INT NULL.
      // Carries client-key identity into messages so the inbox self-echo guard
      // distinguishes two API keys of the SAME developer in the SAME project
      // (e.g. Claude Code vs ChatGPT under one dev account). Additive + NULL
      // default => backward compatible: legacy rows stay NULL and are never
      // suppressed by the NULL-guarded self-echo clause.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND column_name = ''sender_client_key_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/050 step 1 — ADD agent_messages.sender_client_key_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD COLUMN sender_client_key_id INT DEFAULT NULL AFTER sender_developer_id');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX fk_am_sender_key ON agent_messages(sender_client_key_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/050 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/050 step 2: ADD FK fk_am_sender_key (separate check — FK has no
      // IF NOT EXISTS). ON DELETE SET NULL preserves message history when a
      // client key is revoked/deleted. Reuses the same-named index from step 1.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND constraint_name = ''fk_am_sender_key''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/050 step 2 — ADD fk_am_sender_key');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD CONSTRAINT fk_am_sender_key ' +
            '  FOREIGN KEY (sender_client_key_id) REFERENCES client_keys(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/050 step 2 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 1: documents.created_by_client_key_id INT NULL (Spec#13053).
      // Auth-attribution machine granularity: which client key (= machine, per
      // the one-key-per-machine convention) created the document. Additive +
      // NULL default, NO BACKFILL (same rationale as sql/048 — legacy label
      // strings are not authenticated identity).
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        '  AND column_name = ''created_by_client_key_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 1 — ADD documents.created_by_client_key_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE documents ' +
            'ADD COLUMN created_by_client_key_id INT DEFAULT NULL AFTER created_by_developer_id');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX idx_doc_created_by_key ON documents(created_by_client_key_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 2: ADD FK fk_doc_created_by_key (separate check — FK has
      // no IF NOT EXISTS). ON DELETE SET NULL keeps historical rows when a
      // client key is revoked/deleted.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''documents'' ' +
        '  AND constraint_name = ''fk_doc_created_by_key''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 2 — ADD fk_doc_created_by_key');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE documents ' +
            'ADD CONSTRAINT fk_doc_created_by_key ' +
            '  FOREIGN KEY (created_by_client_key_id) REFERENCES client_keys(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 2 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 3: doc_revisions.changed_by_developer_id INT NULL.
      // doc_revisions historically carries only the free-form changed_by
      // VARCHAR label — this adds the authenticated developer identity.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''doc_revisions'' ' +
        '  AND column_name = ''changed_by_developer_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 3 — ADD doc_revisions.changed_by_developer_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE doc_revisions ' +
            'ADD COLUMN changed_by_developer_id INT DEFAULT NULL AFTER changed_by');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX idx_rev_changed_by_dev ON doc_revisions(changed_by_developer_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 3 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 4: ADD FK fk_rev_changed_by_dev.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''doc_revisions'' ' +
        '  AND constraint_name = ''fk_rev_changed_by_dev''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 4 — ADD fk_rev_changed_by_dev');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE doc_revisions ' +
            'ADD CONSTRAINT fk_rev_changed_by_dev ' +
            '  FOREIGN KEY (changed_by_developer_id) REFERENCES developers(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 4 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 5: doc_revisions.changed_by_client_key_id INT NULL.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''doc_revisions'' ' +
        '  AND column_name = ''changed_by_client_key_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 5 — ADD doc_revisions.changed_by_client_key_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE doc_revisions ' +
            'ADD COLUMN changed_by_client_key_id INT DEFAULT NULL AFTER changed_by_developer_id');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX idx_rev_changed_by_key ON doc_revisions(changed_by_client_key_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 5 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/051 step 6: ADD FK fk_rev_changed_by_key.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''doc_revisions'' ' +
        '  AND constraint_name = ''fk_rev_changed_by_key''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 6 — ADD fk_rev_changed_by_key');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE doc_revisions ' +
            'ADD CONSTRAINT fk_rev_changed_by_key ' +
            '  FOREIGN KEY (changed_by_client_key_id) REFERENCES client_keys(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/051 step 6 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/052 step 1: agent_messages.target_client_key_id INT NULL (BR#13641).
      // Symmetric receiver side to sql/050's sender_client_key_id. Two Claude
      // instances of the SAME developer in the SAME project share one mailbox;
      // without a receiver key they cannot be addressed apart, and either one
      // could ack a message meant for the other. NULL = broadcast to every
      // instance => existing rows and non-targeting senders behave as before.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND column_name = ''target_client_key_id''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/052 step 1 — ADD agent_messages.target_client_key_id + idx');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD COLUMN target_client_key_id INT DEFAULT NULL AFTER target_developer_id');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          var IdxQry := MigCtx.CreateQuery(
            'CREATE INDEX fk_am_target_key ON agent_messages(target_client_key_id)');
          try IdxQry.ExecSQL; finally IdxQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/052 step 1 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/052 step 2: ADD FK fk_am_target_key (separate check — FK has no
      // IF NOT EXISTS). ON DELETE SET NULL guards the hard-delete path only;
      // revoke and rotation merely flip is_active, so the dead-key leg in
      // BuildInboxSql / AckAgentMessages is what keeps those messages readable.
      // Reuses the same-named index from step 1.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.table_constraints ' +
        'WHERE table_schema = :db AND table_name = ''agent_messages'' ' +
        '  AND constraint_name = ''fk_am_target_key''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/052 step 2 — ADD fk_am_target_key');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE agent_messages ' +
            'ADD CONSTRAINT fk_am_target_key ' +
            '  FOREIGN KEY (target_client_key_id) REFERENCES client_keys(id) ' +
            '  ON DELETE SET NULL');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/052 step 2 done');
        end;

        // TODO#14654 (FR#14640 AC3): data cleanup — drop the blind lesson->file
        // applies_to edges mx_recall wrote up to build 129 (top-5 by score, no
        // relation check, weight = score/100). Every deliberate writer
        // (mx.Tool.Write, mx_recall since build 130) uses weight 1.0, so
        // weight <> 1.0 on this edge shape is exactly the legacy set.
        // ONE-SHOT, guarded by app_settings 'migration.todo14654_done': a
        // permanent per-boot DELETE would also sweep edges a user sets later
        // via mx_graph_link with a deliberate weight (mxBugChecker finding).
        // Legit relations lost by an early recall binding are recreated on the
        // next recall that names the file.
        var DoneQry := MigCtx.CreateQuery(
          'SELECT 1 FROM app_settings WHERE setting_key = ''migration.todo14654_done''');
        try
          DoneQry.Open;
          if DoneQry.IsEmpty then
          begin
            var CleanQry := MigCtx.CreateQuery(
              'DELETE e FROM graph_edges e ' +
              'JOIN graph_nodes s ON s.id = e.source_node_id ' +
              'JOIN graph_nodes t ON t.id = e.target_node_id ' +
              'WHERE e.edge_type = ''applies_to'' ' +
              'AND s.node_type = ''lesson'' AND t.node_type = ''file'' ' +
              'AND e.weight <> 1.0');
            try
              CleanQry.ExecSQL;
              FLogger.Log(mlInfo, Format(
                'Auto-migrate: TODO#14654 — %d legacy lesson->file applies_to edge(s) (weight<>1.0) removed (one-shot)',
                [CleanQry.RowsAffected]));
            finally
              CleanQry.Free;
            end;
            // Mark AFTER the proven DELETE (lesson#14142: no done-marker before
            // the work it stands for has succeeded).
            var MarkQry := MigCtx.CreateQuery(
              'INSERT INTO app_settings (setting_key, setting_value) ' +
              'VALUES (''migration.todo14654_done'', ''build 130'')');
            try MarkQry.ExecSQL; finally MarkQry.Free; end;
          end;
        finally
          DoneQry.Free;
        end;

        // finding#16788 H3b: data cleanup — summaries stored before build 128
        // with leaked tool-call markup (`…</summary_l1>\n<parameter name=…`,
        // BR#14368). Cut at the first '</summary_l'. The bare
        // '<parameter name="' is NOT a marker here: docs about the defect quote
        // it. A backtick within 20 chars before the marker = quoted, skipped
        // (dry run 2026-09-24: 228 l1 / 27 l2 rows, 4 / 1 of them quoted).
        // updated_at = updated_at keeps the ON UPDATE stamp untouched, so the
        // repair does not rejuvenate every row. ONE-SHOT like TODO#14654; the
        // marker is written only after both UPDATEs succeeded (lesson#14142).
        var SweepDoneQry := MigCtx.CreateQuery(
          'SELECT 1 FROM app_settings WHERE setting_key = ''migration.h3b_summary_sweep_done''');
        try
          SweepDoneQry.Open;
          if SweepDoneQry.IsEmpty then
          begin
            var Swept := 0;
            for var Col in TArray<string>.Create('summary_l1', 'summary_l2') do
            begin
              var SweepQry := MigCtx.CreateQuery(
                'UPDATE documents SET updated_at = updated_at, ' + Col + ' = ' +
                // REGEXP, not TRIM: strips CR/LF/tab like TrimRight in RepairLeakedSummary
                'REGEXP_REPLACE(LEFT(' + Col + ', LOCATE(''</summary_l'', ' + Col + ') - 1), ''[[:space:]]+$'', '''') ' +
                'WHERE LOCATE(''</summary_l'', ' + Col + ') > 0 ' +  // pos 1 = all markup -> ''
                'AND SUBSTRING(' + Col + ', GREATEST(LOCATE(''</summary_l'', ' + Col + ') - 20, 1), 20) ' +
                'NOT LIKE ''%`%''');
              try
                SweepQry.ExecSQL;
                Inc(Swept, SweepQry.RowsAffected);
              finally
                SweepQry.Free;
              end;
            end;
            FLogger.Log(mlInfo, Format(
              'Auto-migrate: H3b — %d leaked-markup summary field(s) repaired (one-shot)', [Swept]));
            var SweepMarkQry := MigCtx.CreateQuery(
              'INSERT INTO app_settings (setting_key, setting_value) ' +
              'VALUES (''migration.h3b_summary_sweep_done'', ''build 133'')');
            try SweepMarkQry.ExecSQL; finally SweepMarkQry.Free; end;
          end;
        finally
          SweepDoneQry.Free;
        end;

        // FR#16796: data cleanup — the removed B7.2 stub job overwrote status
        // with 'stub_candidate' and never logged the prior value. Restore to
        // 'active': it is the most frequent non-archived status of EVERY
        // affected doc_type (count 2026-09-24: lesson 93%, note 87%, todo 89%,
        // bugreport 56%, FR 52%, plan ~35% vs draft ~27%). Best-effort, not an
        // exact restore — an over-surfaced item is visible and can be archived,
        // a hidden one is not. updated_at = updated_at: no rejuvenation.
        var StubDoneQry := MigCtx.CreateQuery(
          'SELECT 1 FROM app_settings WHERE setting_key = ''migration.fr16796_stub_restore_done''');
        try
          StubDoneQry.Open;
          if StubDoneQry.IsEmpty then
          begin
            var StubQry := MigCtx.CreateQuery(
              'UPDATE documents SET updated_at = updated_at, status = ''active'' ' +
              'WHERE status = ''stub_candidate''');
            try
              StubQry.ExecSQL;
              FLogger.Log(mlInfo, Format(
                'Auto-migrate: FR#16796 - %d stub_candidate doc(s) restored to active (one-shot)',
                [StubQry.RowsAffected]));
            finally
              StubQry.Free;
            end;
            var StubMarkQry := MigCtx.CreateQuery(
              'INSERT INTO app_settings (setting_key, setting_value) ' +
              'VALUES (''migration.fr16796_stub_restore_done'', ''build 134'')');
            try StubMarkQry.ExecSQL; finally StubMarkQry.Free; end;
          end;
        finally
          StubDoneQry.Free;
        end;
      finally
        MigQry.Free;
      end;

      // sql/053: client_keys device binding (Spec#17110, Plan#17121 M1).
      // key_kind unbound|device|cloud (VARCHAR, ENUM-free per sql/041); cloud is
      // set by an admin only, never automatically. Sentinel = the LAST column; the
      // ALTER uses ADD COLUMN IF NOT EXISTS per column, so a partial run
      // (crash mid-batch) is completed on the next boot.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''client_keys'' ' +
        '  AND column_name = ''last_seen_proxy_version''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/053 — ADD client_keys device binding columns');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE client_keys ' +
            'ADD COLUMN IF NOT EXISTS key_kind VARCHAR(16) NOT NULL DEFAULT ''unbound'' AFTER is_active, ' +
            'ADD COLUMN IF NOT EXISTS device_id VARCHAR(64) DEFAULT NULL AFTER key_kind, ' +
            'ADD COLUMN IF NOT EXISTS bound_at DATETIME DEFAULT NULL AFTER device_id, ' +
            'ADD COLUMN IF NOT EXISTS bound_host VARCHAR(255) DEFAULT NULL AFTER bound_at, ' +
            'ADD COLUMN IF NOT EXISTS last_seen_device_id VARCHAR(64) DEFAULT NULL AFTER bound_host, ' +
            'ADD COLUMN IF NOT EXISTS last_seen_proxy_version VARCHAR(32) DEFAULT NULL AFTER last_seen_device_id');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/053 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/054: access_audit (Spec#19960, Plan#19964 M1). Append-only log of
      // project access changes, written by mx.Logic.AccessWrite.pas. Sentinel =
      // the table; CREATE TABLE IF NOT EXISTS keeps a re-run harmless.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.tables ' +
        'WHERE table_schema = :db AND table_name = ''access_audit''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/054 — CREATE access_audit');
          var DdlQry := MigCtx.CreateQuery(
            'CREATE TABLE IF NOT EXISTS access_audit (' +
            '  id BIGINT NOT NULL AUTO_INCREMENT,' +
            '  created_at_utc DATETIME(3) NOT NULL,' +
            '  actor_developer_id INT DEFAULT NULL,' +
            '  project_id INT NOT NULL,' +
            '  target_developer_id INT DEFAULT NULL,' +
            '  action VARCHAR(20) NOT NULL,' +
            '  level_before VARCHAR(30) NOT NULL DEFAULT '''',' +
            '  level_after VARCHAR(30) NOT NULL DEFAULT '''',' +
            '  source VARCHAR(50) NOT NULL DEFAULT '''',' +
            '  PRIMARY KEY (id),' +
            '  KEY idx_audit_project (project_id, created_at_utc),' +
            '  KEY idx_audit_target (target_developer_id, created_at_utc),' +
            '  KEY idx_audit_actor (actor_developer_id, created_at_utc)' +
            ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/054 done');
        end;
      finally
        MigQry.Free;
      end;

      // sql/055: projects.is_private (Spec#19960, Plan#19964 M2.1). Sentinel =
      // the column; default 0 keeps every existing project public.
      MigQry := MigCtx.CreateQuery(
        'SELECT 1 FROM information_schema.columns ' +
        'WHERE table_schema = :db AND table_name = ''projects'' ' +
        '  AND column_name = ''is_private''');
      try
        MigQry.ParamByName('db').AsWideString :=FConfig.DBDatabase;
        MigQry.Open;
        if MigQry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Auto-migrate: sql/055 — ADD projects.is_private');
          var DdlQry := MigCtx.CreateQuery(
            'ALTER TABLE projects ' +
            'ADD COLUMN IF NOT EXISTS is_private TINYINT(1) NOT NULL DEFAULT 0 ' +
            'AFTER is_active');
          try DdlQry.ExecSQL; finally DdlQry.Free; end;
          FLogger.Log(mlInfo, 'Auto-migrate: sql/055 done');
        end;
      finally
        MigQry.Free;
      end;
    finally
      MigCtx := nil;
    end;
  except
    on E: Exception do
      FLogger.Log(mlError, 'Auto-migrate failed: ' + E.Message);
  end;

  // Spec#19960: without these objects the ACL denies every project, also for
  // admins. Stop here instead of running a server that refuses all access.
  try
    var CheckCtx := FPool.AcquireContext;
    var CheckQry := CheckCtx.CreateQuery(
      'SELECT p.is_private, (SELECT COUNT(*) FROM access_audit WHERE 1 = 0) ' +
      'FROM projects p WHERE 1 = 0');
    try
      CheckQry.Open;
    finally
      CheckQry.Free;
    end;
  except
    on E: Exception do
    begin
      FLogger.Log(mlError, 'Schema incomplete after auto-migrate. The database ' +
        'user needs CREATE and ALTER rights: ' + E.Message);
      FHost.OnError('Schema incomplete after auto-migrate: ' + E.Message);
      raise;
    end;
  end;

  // 5c. Ensure SelfSlug project exists in DB
  try
    var EnsureCtx := FPool.AcquireContext;
    try
      var EnsureQry := EnsureCtx.CreateQuery(
        'INSERT IGNORE INTO projects (slug, name, path, is_active, created_at) ' +
        'VALUES (:slug, :name, :path, TRUE, NOW())');
      try
        EnsureQry.ParamByName('slug').AsWideString :=FConfig.SelfSlug;
        EnsureQry.ParamByName('name').AsWideString :=FConfig.SelfSlug + ' — MCP Server';
        EnsureQry.ParamByName('path').AsWideString :=ExtractFilePath(ParamStr(0));
        EnsureQry.ExecSQL;
        if EnsureQry.RowsAffected > 0 then
          FLogger.Log(mlInfo, 'Auto-created project: ' + FConfig.SelfSlug);
      finally
        EnsureQry.Free;
      end;
    finally
      EnsureCtx := nil;
    end;
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Could not ensure SelfSlug project: ' + E.Message);
  end;

  // 6. Diagnostics
  RunDiagnostics;

  // 6b. Auto-cleanup old session notes
  RunAutoCleanup;

  // 6b'. FR#2936 M3.4a — Key-Expiry Warning Cadence (14d/7d/3d/24h/1h)
  // Boot-integrated (per Plan#3266 M3.4a alternative). Timer-based promotion
  // is a follow-up once boot-cadence proves stable.
  RunKeyExpiryWarningCadence;

  // 6c. Predictive Prefetch: Boot-Time Scoring
  try
    var Prefetch := TMxPrefetchCalculator.Create(FPool, FLogger);
    try
      Prefetch.SessionWindow := FConfig.PrefetchSessionWindow;
      Prefetch.Calculate;
    finally
      Prefetch.Free;
    end;
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Prefetch calculation skipped: ' + E.Message);
  end;

  // 6d. Auto-backup if stale or missing
  RunAutoBackup;

  // 6e. Record boot timestamp for /health endpoint
  MxSetBootTime(Now);

  // 7. Tool registry + MCP server (Sparkle, replaces TMS AI Studio — ADR-0008)
  SetupServer;

  // 8. Admin server (optional)
  if FConfig.AdminPort > 0 then
    FAdminServer := TMxAdminServer.Create(FPool, FConfig, FLogger);

  // 9. Shutdown event (needed by AI Batch timer thread)
  FShutdownEvent := TEvent.Create(nil, True, False, '');

  // 10. AI Batch: Boot-time autonomous data maintenance (AFTER MCP server is ready)
  //    FAIBatch lives until Destroy — claude.exe thread runs in background
  try
    FAIBatch := TMxAIBatchRunner.Create(FPool, FConfig, FLogger, FShutdownEvent);
    FAIBatch.RunAll;  // Starts claude.exe thread, returns immediately
    FAIBatch.StartBatchTimer;  // Periodic embedding refresh

    // Initialize HybridSearch global (used by HandleSearch)
    if FConfig.EmbeddingEnabled and (FConfig.EmbeddingApiKey <> '') then
    begin
      GHybridSearch := TMxHybridSearch.Create(
        TMxEmbeddingClient.Create(FConfig, FLogger), FConfig, FLogger);
      FLogger.Log(mlInfo, 'Semantic Search: enabled (provider: ' +
        FConfig.EmbeddingUrl + ')');
    end;
  except
    on E: Exception do
    begin
      FLogger.Log(mlWarning, 'AI Batch skipped: ' + E.Message);
      FreeAndNil(FAIBatch);
    end;
  end;
end;

destructor TMxServerBoot.Destroy;
begin
  // Unregister console handler FIRST to prevent Use-After-Free
  {$IFDEF MSWINDOWS}
  if FConsoleHandlerRegistered then
    SetConsoleCtrlHandler(@ConsoleCtrlHandler, False);
  {$ENDIF}
  GShutdownEvent := nil;

  if Assigned(FLogger) then
    FLogger.Log(mlInfo, 'Shutting down...');

  // Stop MCP server first (no new requests), then cleanup
  FreeAndNil(FMcpServer);
  FreeAndNil(FAdminServer);
  // Now safe to free HybridSearch (no more worker threads accessing it)
  FreeAndNil(GHybridSearch);
  // AI Batch: Wait for claude.exe thread before freeing Pool
  FreeAndNil(FAIBatch);
  FreeAndNil(FRegistry);
  FreeAndNil(FAuth);
  FreeAndNil(FPool);
  FreeAndNil(FConfig);
  FreeAndNil(FShutdownEvent);

  // Release logger last — other destructors may still log
  FLogger := nil;

  inherited;
end;

procedure TMxServerBoot.EnsureDatabase;
var
  Link: TFDPhysMySQLDriverLink;
  Conn: TFDConnection;
  Qry: TFDQuery;
  SafeName: string;
begin
  if FConfig.DBDatabase = '' then
    raise Exception.Create('Database name is empty in INI [Database] Database=');

  // Sanitize: only allow alphanumeric + underscore
  SafeName := FConfig.DBDatabase;
  for var I := Length(SafeName) downto 1 do
    if not CharInSet(SafeName[I], ['a'..'z','A'..'Z','0'..'9','_']) then
      raise Exception.CreateFmt('Invalid database name "%s" — only a-z, 0-9, _ allowed', [SafeName]);

  Link := TFDPhysMySQLDriverLink.Create(nil);
  try
    Link.VendorHome := FConfig.VendorHome;
    Link.VendorLib := 'libmariadb.dll';

    Conn := TFDConnection.Create(nil);
    try
      Conn.DriverName := 'MySQL';
      Conn.Params.Values['Server'] := FConfig.DBHost;
      Conn.Params.Values['Port'] := IntToStr(FConfig.DBPort);
      Conn.Params.UserName := FConfig.DBUsername;
      Conn.Params.Password := FConfig.DBPassword;
      Conn.Params.Values['CharacterSet'] := 'utf8mb4';
      Conn.LoginPrompt := False;
      Conn.Open;

      Qry := TFDQuery.Create(nil);
      try
        Qry.Connection := Conn;
        Qry.SQL.Text := 'SELECT SCHEMA_NAME FROM INFORMATION_SCHEMA.SCHEMATA WHERE SCHEMA_NAME = :db';
        Qry.ParamByName('db').AsWideString :=SafeName;
        Qry.Open;
        if Qry.IsEmpty then
        begin
          FLogger.Log(mlInfo, 'Database "' + SafeName + '" not found — creating');
          Conn.ExecSQL('CREATE DATABASE `' + SafeName +
            '` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci');
          FLogger.Log(mlInfo, 'Database "' + SafeName + '" created');
        end;
      finally
        Qry.Free;
      end;
    finally
      Conn.Free;
    end;
  finally
    Link.Free;
  end;
end;

procedure TMxServerBoot.RunAutoSchema;
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  SetupPath, MysqlExe, CmdLine, BatFile, CredFile, ErrFile: string;
  NeedSetup: Boolean;
  {$IFDEF MSWINDOWS}
  SI: TStartupInfo;
  PI: TProcessInformation;
  ExitCode: DWORD;
  {$ENDIF}
begin
  NeedSetup := False;
  Ctx := FPool.AcquireContext;
  try
    // Check if schema_meta table exists (= schema is installed)
    try
      Qry := Ctx.CreateQuery('SELECT 1 FROM schema_meta LIMIT 1');
      try
        Qry.Open;
      finally
        Qry.Free;
      end;
    except
      NeedSetup := True;
    end;

    if not NeedSetup then
    begin
      FLogger.Log(mlDebug, 'Schema check: OK');
      Exit;
    end;

    // Schema is missing — look for setup.sql
    SetupPath := ExtractFilePath(ParamStr(0)) + 'sql' + PathDelim + 'setup.sql';
    if not FileExists(SetupPath) then
    begin
      FLogger.Log(mlError, 'Database is empty and setup.sql not found at ' + SetupPath);
      FLogger.Log(mlError, 'Please run: mysql -u root -p ' + FConfig.DBDatabase + ' < sql/setup.sql');
      raise Exception.Create('Empty database — run setup.sql first (see log)');
    end;

    FLogger.Log(mlInfo, 'Empty database detected — running setup.sql via mysql CLI');
    FLogger.Log(mlDebug, 'VendorHome: ' + FConfig.VendorHome);

    // Find mysql client binary (same location as mysqldump)
    MysqlExe := IncludeTrailingPathDelimiter(FConfig.VendorHome) + 'bin' + PathDelim + 'mariadb.exe';
    if not FileExists(MysqlExe) then
      MysqlExe := IncludeTrailingPathDelimiter(FConfig.VendorHome) + 'bin' + PathDelim + 'mysql.exe';
    if not FileExists(MysqlExe) then
    begin
      FLogger.Log(mlError, 'mysql/mariadb client not found at ' + FConfig.VendorHome + '\bin\');
      FLogger.Log(mlError, 'Please run manually: mysql -u root -p ' + FConfig.DBDatabase + ' < sql/setup.sql');
      raise Exception.Create('Cannot auto-import schema — mysql client not found (see log)');
    end;
    FLogger.Log(mlDebug, 'MySQL client: ' + MysqlExe);

    // Use --defaults-extra-file to avoid password on command line / in batch file.
    // Same pattern as backup (mx.Admin.Api.Global.pas).
    CredFile := TPath.Combine(ExtractFilePath(ParamStr(0)), '.setup_creds.cnf');
    BatFile := TPath.Combine(ExtractFilePath(ParamStr(0)), '.setup_import.bat');
    ErrFile := TPath.Combine(ExtractFilePath(ParamStr(0)), '.setup_error.txt');
    try
      // Write temp credentials file (no password on CLI, no batch escaping issues)
      var Creds := TStringList.Create;
      try
        Creds.Add('[client]');
        Creds.Add(FConfig.DBPasswordOption);
        Creds.SaveToFile(CredFile, TEncoding.ANSI);
      finally
        Creds.Free;
      end;

      // Write batch file with < redirect (mysql needs shell for stdin redirect)
      var BatLines := TStringList.Create;
      try
        BatLines.Add('@echo off');
        BatLines.Add(Format('"%s" --defaults-extra-file="%s" --host=%s --port=%d -u %s %s < "%s" 2> "%s"',
          [MysqlExe, CredFile, FConfig.DBHost, FConfig.DBPort,
           FConfig.DBUsername, FConfig.DBDatabase, SetupPath, ErrFile]));
        BatLines.SaveToFile(BatFile, TEncoding.ANSI);
      finally
        BatLines.Free;
      end;

      CmdLine := '"' + BatFile + '"';

      {$IFDEF MSWINDOWS}
      FLogger.Log(mlDebug, 'Importing schema via: ' + MysqlExe);

      FillChar(SI, SizeOf(SI), 0);
      SI.cb := SizeOf(SI);
      SI.dwFlags := STARTF_USESHOWWINDOW;
      SI.wShowWindow := SW_HIDE;
      FillChar(PI, SizeOf(PI), 0);

      if not CreateProcess(nil, PChar(CmdLine), nil, nil, False,
        CREATE_NO_WINDOW, nil, nil, SI, PI) then
        raise Exception.Create('CreateProcess error ' + IntToStr(GetLastError));

      var WaitResult := WaitForSingleObject(PI.hProcess, 120000); // max 2 min
      if WaitResult = WAIT_TIMEOUT then
      begin
        TerminateProcess(PI.hProcess, 1);
        FLogger.Log(mlError, 'mysql process timed out after 120s — terminated');
      end;
      GetExitCodeProcess(PI.hProcess, ExitCode);
      CloseHandle(PI.hProcess);
      CloseHandle(PI.hThread);

      if ExitCode <> 0 then
      begin
        FLogger.Log(mlError, 'mysql exit code ' + IntToStr(ExitCode));
        try
          FLogger.Log(mlError, 'mysql: ' + Trim(TFile.ReadAllText(ErrFile, TEncoding.ANSI)));
        except
          // Missing or still held by a client that outlived the timeout: the
          // exit code above and the hint below matter more
        end;
        FLogger.Log(mlError, 'Please run manually: mysql -u root -p ' + FConfig.DBDatabase + ' < sql/setup.sql');
        raise Exception.Create('Auto-schema failed — mysql exit code ' + IntToStr(ExitCode));
      end;
      {$ENDIF}

      FLogger.Log(mlInfo, 'Auto-schema: setup.sql imported successfully via mysql CLI');
    finally
      // Clean up temp files (creds file contains password)
      if FileExists(CredFile) then
        System.SysUtils.DeleteFile(CredFile);
      if FileExists(BatFile) then
        System.SysUtils.DeleteFile(BatFile);
      if FileExists(ErrFile) then
        System.SysUtils.DeleteFile(ErrFile);
    end;
  finally
    Ctx := nil;
  end;
end;

procedure TMxServerBoot.RunAutoCleanup;
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  Count: Integer;
begin
  try
    Ctx := FPool.AcquireContext;
    Count := 0;

    Qry := Ctx.CreateQuery(
      'SELECT id, content FROM documents ' +
      'WHERE doc_type = ''session_note'' ' +
      '  AND status IN (''active'', ''draft'') ' +
      '  AND updated_at < NOW() - INTERVAL 30 DAY');
    try
      Qry.Open;
      while not Qry.Eof do
      begin
        if Pos('- [ ]', Qry.FieldByName('content').AsString) = 0 then
        begin
          var UpdQry := Ctx.CreateQuery(
            'UPDATE documents SET status = ''archived'' WHERE id = :id');
          try
            UpdQry.ParamByName('id').AsInteger := Qry.FieldByName('id').AsInteger;
            UpdQry.ExecSQL;
            Inc(Count);
          finally
            UpdQry.Free;
          end;
        end;
        Qry.Next;
      end;
    finally
      Qry.Free;
    end;

    // Retention cleanup: purge access_log entries older than 90 days
    Qry := Ctx.CreateQuery(
      'DELETE FROM access_log WHERE created_at < DATE_SUB(NOW(), INTERVAL 90 DAY)');
    try
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    // Retention cleanup: purge tool_call_log entries older than 90 days
    Qry := Ctx.CreateQuery(
      'DELETE FROM tool_call_log WHERE created_at < DATE_SUB(NOW(), INTERVAL 90 DAY)');
    try
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;

    if Count > 0 then
      FLogger.Log(mlInfo, Format('Auto-cleanup: %d old session notes archived', [Count]))
    else
      FLogger.Log(mlDebug, 'Auto-cleanup: no stale session notes found');
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Auto-cleanup failed: ' + E.Message);
  end;
end;

procedure TMxServerBoot.RunAutoBackup;
var
  BackupDir, BackupFile: string;
  Files: TStringDynArray;
  I: Integer;
  BestTime, LastTime: TDateTime;
  AgeHours: Double;
begin
  try
    BackupDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'backups';
    if not TDirectory.Exists(BackupDir) then
      ForceDirectories(BackupDir);

    // Find newest .sql backup
    BestTime := 0;
    Files := TDirectory.GetFiles(BackupDir, '*.sql');
    for I := 0 to High(Files) do
    begin
      LastTime := TFile.GetLastWriteTime(Files[I]);
      if LastTime > BestTime then
        BestTime := LastTime;
    end;

    if BestTime > 0 then
      AgeHours := HourSpan(Now, BestTime)
    else
      AgeHours := 9999; // no backup found

    if AgeHours > 24 then
    begin
      BackupFile := MxRunBackup(FConfig, FLogger);
      FLogger.Log(mlInfo, Format('Auto-backup: %s (%d bytes)',
        [ExtractFileName(BackupFile), TFile.GetSize(BackupFile)]));
    end
    else
      FLogger.Log(mlDebug, Format('Auto-backup: skipped (last backup %.1f hours ago)',
        [AgeHours]));
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Auto-backup failed: ' + E.Message);
  end;
end;

// FR#2936 M3.4a — Key-Expiry Warning Cadence Writer.
// Emits an agent_message per client_key when the remaining-lifetime crosses a
// cadence stage (14d/7d/3d/24h/1h). Dedupe via client_keys.last_warned_stage
// (sql/049 step 2). Monotonic: only advances stages (LastOrdinal → NewOrdinal
// where New > Last); a re-extended expiry does not re-emit earlier stages.
// Bypasses developers.accept_agent_messages opt-out (security-critical, per
// M3.2 admin-priority-override semantics).
function KeyStageOrdinal(const AStage: string): Integer;
begin
  if AStage = '1h' then Result := 5
  else if AStage = '24h' then Result := 4
  else if AStage = '3d' then Result := 3
  else if AStage = '7d' then Result := 2
  else if AStage = '14d' then Result := 1
  else Result := 0;
end;

procedure TMxServerBoot.RunKeyExpiryWarningCadence;
const
  // SQL fragment translating a stage label to its monotonic ordinal.
  // Used both for the atomic "advance-only" UPDATE (mxBugChecker WARN#2 TOCTOU)
  // and would be a duplicate-safe guard against concurrent boots.
  STAGE_ORDINAL_SQL =
    '(CASE %s WHEN ''1h'' THEN 5 WHEN ''24h'' THEN 4 WHEN ''3d'' THEN 3 ' +
    'WHEN ''7d'' THEN 2 WHEN ''14d'' THEN 1 ELSE 0 END)';
var
  Ctx: IMxDbContext;
  Qry, InsQry, UpdQry: TFDQuery;
  KeyId, DevId, TargetProjectId: Integer;
  LastStage, NewStage, KeyName, Payload: string;
  HoursLeft: Double;
  Rows: Integer;
  Msg: TJSONObject;
  EmittedCount, FailedCount: Integer;
begin
  EmittedCount := 0;
  FailedCount := 0;
  try
    Ctx := FPool.AcquireContext;

    // Select active keys in the 14-day warning horizon. Skip already-expired
    // keys (grace-period handled by ValidateKey), revoked keys, and keys whose
    // developer has no project access (no inbox surface). hours_left computed
    // server-side via TIMESTAMPDIFF — TZ/clock-skew safe (mxBugChecker WARN#5).
    Qry := Ctx.CreateQuery(
      'SELECT ck.id, ck.developer_id, ck.name, ' +
      '       COALESCE(ck.last_warned_stage, '''') AS last_stage, ' +
      '       TIMESTAMPDIFF(SECOND, NOW(), ck.expires_at) / 3600.0 AS hours_left, ' +
      '       (SELECT MIN(project_id) FROM developer_project_access ' +
      '          WHERE developer_id = ck.developer_id) AS target_project_id ' +
      'FROM client_keys ck ' +
      'WHERE ck.revoked_at IS NULL ' +
      '  AND ck.is_active = 1 ' +
      '  AND ck.expires_at IS NOT NULL ' +
      '  AND ck.expires_at > NOW() ' +
      '  AND ck.expires_at <= DATE_ADD(NOW(), INTERVAL 14 DAY)');
    try
      Qry.Open;
      while not Qry.Eof do
      begin
        try
          KeyId     := Qry.FieldByName('id').AsInteger;
          DevId     := Qry.FieldByName('developer_id').AsInteger;
          LastStage := Qry.FieldByName('last_stage').AsString;
          KeyName   := Qry.FieldByName('name').AsString;
          HoursLeft := Qry.FieldByName('hours_left').AsFloat;
          TargetProjectId := Qry.FieldByName('target_project_id').AsInteger;

          if HoursLeft <= 1.0 then NewStage := '1h'
          else if HoursLeft <= 24.0 then NewStage := '24h'
          else if HoursLeft <= 72.0 then NewStage := '3d'
          else if HoursLeft <= 168.0 then NewStage := '7d'
          else NewStage := '14d';

          // Cheap app-level guard; authoritative atomic check is in the UPDATE.
          if KeyStageOrdinal(NewStage) <= KeyStageOrdinal(LastStage) then
          begin
            Qry.Next;
            Continue;
          end;

          // No project ACL row => no inbox target. Stage is not advanced, so
          // log per run for each key at a new stage; the mx_session_start
          // warning on the key in use covers this case.
          if TargetProjectId <= 0 then
          begin
            FLogger.Log(mlInfo, Format(
              'Key-expiry cadence: key_id=%d stage=%s has no inbox target ' +
              '(developer without project access); see session_start warning',
              [KeyId, NewStage]));
            Qry.Next;
            Continue;
          end;

          // Atomic advance-only UPDATE — serialises concurrent boots + rules
          // out redundant emissions. RowsAffected=0 => another process already
          // recorded this (or a later) stage → skip INSERT.
          UpdQry := Ctx.CreateQuery(
            'UPDATE client_keys SET last_warned_stage = :st ' +
            'WHERE id = :id ' +
            '  AND ' + Format(STAGE_ORDINAL_SQL, ['COALESCE(last_warned_stage, '''')']) +
            '       < ' + Format(STAGE_ORDINAL_SQL, [':st']));
          Rows := 0;
          try
            UpdQry.ParamByName('st').AsWideString := NewStage;
            UpdQry.ParamByName('id').AsInteger := KeyId;
            UpdQry.ExecSQL;
            Rows := UpdQry.RowsAffected;
          finally
            UpdQry.Free;
          end;

          if Rows <= 0 then
          begin
            Qry.Next;
            Continue;
          end;

          // Build payload via TJSONObject — escapes \ " \n \r \t correctly.
          Msg := TJSONObject.Create;
          try
            Msg.AddPair('type', 'key_expiry_warning');
            Msg.AddPair('key_id', TJSONNumber.Create(KeyId));
            Msg.AddPair('key_name', KeyName);
            Msg.AddPair('stage', NewStage);
            Msg.AddPair('hours_left', TJSONNumber.Create(HoursLeft));
            Payload := Msg.ToJSON;
          finally
            Msg.Free;
          end;

          // sender_project_id must satisfy FK → reuse TargetProjectId (same as
          // target; system-originated, sender_session_id=0 + sender_developer_id=0
          // are the sentinels that identify system messages).
          InsQry := Ctx.CreateQuery(
            'INSERT INTO agent_messages ' +
            '(sender_session_id, sender_project_id, sender_developer_id, ' +
            ' target_project_id, target_developer_id, message_type, payload, ' +
            ' priority, expires_at) ' +
            'VALUES (0, :pid, 0, :pid, :did, ''key_expiry_warning'', :pl, ' +
            '        CASE WHEN :st IN (''24h'',''1h'') THEN ''urgent'' ELSE ''normal'' END, ' +
            '        DATE_ADD(NOW(), INTERVAL 7 DAY))');
          try
            InsQry.ParamByName('pid').AsInteger := TargetProjectId;
            InsQry.ParamByName('did').AsInteger := DevId;
            InsQry.ParamByName('pl').AsWideString := Payload;
            InsQry.ParamByName('st').AsWideString := NewStage;
            InsQry.ExecSQL;
          finally
            InsQry.Free;
          end;

          Inc(EmittedCount);
        except
          on E: Exception do
          begin
            // Per-key isolation (mxBugChecker WARN#7) — one bad key must not
            // abort the remainder of the horizon.
            FLogger.Log(mlWarning, Format(
              'Key-expiry cadence: key_id=%d failed (%s)', [KeyId, E.Message]));
            Inc(FailedCount);
          end;
        end;
        Qry.Next;
      end;
    finally
      Qry.Free;
    end;

    if (EmittedCount > 0) or (FailedCount > 0) then
      FLogger.Log(mlInfo, Format(
        'Key-expiry cadence: %d warnings emitted, %d failed',
        [EmittedCount, FailedCount]))
    else
      FLogger.Log(mlDebug, 'Key-expiry cadence: no stage transitions');
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Key-expiry cadence failed: ' + E.Message);
  end;
end;

procedure TMxServerBoot.RunDiagnostics;
var
  Ctx: IMxDbContext;
  Qry: TFDQuery;
  SchemaVersion, BackupValue: string;
begin
  FLogger.Log(mlDebug, 'Running startup diagnostics');

  // DB connection test
  if FPool.TestConnection then
    FLogger.Log(mlDebug, 'DB connection OK')
  else
  begin
    FLogger.Log(mlError, 'DB connection FAILED');
    raise Exception.Create('Database connection failed');
  end;

  Ctx := FPool.AcquireContext;

  // Schema version check
  try
    Qry := Ctx.CreateQuery(
      'SELECT MAX(id) AS ver FROM documents');
    try
      Qry.Open;
      SchemaVersion := Qry.FieldByName('ver').AsString;
      FLogger.Log(mlDebug, 'DB max doc_id: ' + SchemaVersion);
    finally
      Qry.Free;
    end;
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Schema version check failed: ' + E.Message);
  end;

  // Backup freshness check
  try
    Qry := Ctx.CreateQuery(
      'SELECT de.env_value FROM developer_environments de ' +
      'JOIN projects p ON de.project_id = p.id ' +
      'WHERE p.slug = ''_global'' AND de.env_key = ''last_backup_date'' ' +
      'ORDER BY de.updated_at DESC LIMIT 1');
    try
      Qry.Open;
      if not Qry.IsEmpty then
        FLogger.Log(mlDebug, 'Last backup: ' + Qry.FieldByName('env_value').AsString)
      else
        FLogger.Log(mlDebug, 'No backup date recorded');
    finally
      Qry.Free;
    end;
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Backup check skipped: ' + E.Message);
  end;

  // Project path validation removed: paths are client-side (developer machines),
  // not server-side. Checking them on the server produces false warnings.

  // Ensure _global sentinel project exists
  try
    Qry := Ctx.CreateQuery(
      'INSERT IGNORE INTO projects (slug, name, path) VALUES (''_global'', ''Global'', '''')');
    try
      Qry.ExecSQL;
    finally
      Qry.Free;
    end;
  except
    on E: Exception do
      FLogger.Log(mlWarning, 'Could not ensure _global project: ' + E.Message);
  end;

  FLogger.Log(mlDebug, 'Diagnostics complete');
end;

procedure TMxServerBoot.SetupServer;
begin
  // Register all tools in the fluent registry
  FRegistry := TMxMcpRegistry.Create;
  TMxToolRegistry.RegisterAll(FRegistry);
  FLogger.Log(mlDebug, Format('Tool registry: %d tools registered', [FRegistry.ToolCount]));

  // Create Sparkle-based MCP server (replaces TMS AI Studio — ADR-0008)
  FMcpServer := TMxMcpServer.Create(FPool, FAuth, FRegistry, FConfig, FLogger);
end;

procedure TMxServerBoot.SetupShutdownHandler;
begin
  GShutdownEvent := FShutdownEvent;
  {$IFDEF MSWINDOWS}
  SetConsoleCtrlHandler(@ConsoleCtrlHandler, True);
  FConsoleHandlerRegistered := True;
  {$ENDIF}
end;

procedure TMxServerBoot.Start;
begin
  try
    FMcpServer.Start;
  except
    on E: Exception do
    begin
      FLogger.Log(mlError, 'MCP server failed to start: ' + E.Message);
      if Pos('Could not add', E.Message) > 0 then
      begin
        FLogger.Log(mlError, 'Fix: run as Administrator, or reserve the URL:');
        FLogger.Log(mlError, '  netsh http add urlacl url=' +
          mxListenerPrefix(FConfig.BindAddress, FConfig.ServerPort) + ' sddl=D:(A;;GX;;;WD)');
        if FConfig.AdminPort > 0 then
          FLogger.Log(mlError, '  netsh http add urlacl url=' +
            mxListenerPrefix(FConfig.AdminBindAddress, FConfig.AdminPort) + ' sddl=D:(A;;GX;;;WD)');
      end;
      FHost.OnError('MCP server failed to start on port ' +
        IntToStr(FConfig.ServerPort) + ': ' + E.Message);
      raise;
    end;
  end;
  FLogger.Log(mlInfo, 'Server running on ' +
    mxListenerPrefix(FConfig.BindAddress, FConfig.ServerPort));
  if Pos('+', mxListenerPrefix(FConfig.BindAddress, FConfig.ServerPort)) = 0 then
    FLogger.Log(mlInfo, 'Host-bound listener: requires "netsh http add urlacl url=' +
      mxListenerPrefix(FConfig.BindAddress, FConfig.ServerPort) +
      '" and no http://+ reservation on that port (else 503)');

  if Assigned(FAdminServer) then
  begin
    FAdminServer.Start;
    if Pos('+', mxListenerPrefix(FConfig.AdminBindAddress, FConfig.AdminPort)) = 0 then
      FLogger.Log(mlInfo, 'Host-bound admin listener: requires "netsh http add urlacl url=' +
        mxListenerPrefix(FConfig.AdminBindAddress, FConfig.AdminPort) +
        '" and no http://+ reservation on that port (else 503)');
  end;

  // Self-Update: register stop callback so MxSelfUpdate_InstallAndRestart
  // can gracefully stop Sparkle listeners before the exe is replaced (T11).
  mx.Logic.SelfUpdate.MxSelfUpdate_RegisterStopProc(
    procedure
    begin
      if Assigned(FAdminServer) then FAdminServer.Stop;
      if Assigned(FMcpServer)   then FMcpServer.Stop;
    end);

  FHost.OnStarted(FConfig.ServerPort, FConfig.AdminPort);
end;

procedure TMxServerBoot.Stop;
begin
  FLogger.Log(mlInfo, 'Shutdown signal received');
  if Assigned(FAdminServer) then
    FAdminServer.Stop;
  FMcpServer.Stop;
  FHost.OnStopped;
  FLogger.Log(mlInfo, 'Clean shutdown complete');
end;

procedure TMxServerBoot.Run;
begin
  Start;
  try
    if not FHost.IsGUIMode then
      SetupShutdownHandler;
    FShutdownEvent.WaitFor(INFINITE);
  finally
    Stop;
  end;
end;

end.
