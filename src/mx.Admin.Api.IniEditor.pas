unit mx.Admin.Api.IniEditor;

// FR#3610 — Admin-UI Runtime Config editor for mxLoreMCP.ini.
//
// Two endpoints:
//   GET /api/ini         -> all known settings with value, tier and is_set
//   PUT /api/ini         -> body {section, key, value}, accepts only editable
//
// SETTINGS below is the complete list of what the server reads from the INI.
// A key that is not in it has no effect: GET only names it under 'unused', PUT
// refuses it. When mx.Config.pas or MxSelfUpdate_LoadConfig reads a new key,
// add it here.
//
// Tiers:
//   stSecret    - value hidden as "***", never PUT-accepted
//   stReadOnly  - actual value shown, PUT rejected with 403: keys that can lock
//                 the admin out (address, port, database), and keys that decide
//                 which program is started or where data and keys are sent
//   stEditable  - value shown, PUT accepted after the pattern check
//
// Every value is read once at server start, so each change needs a restart.

interface

uses
  Sparkle.HttpServer.Context,
  mx.Types, mx.Data.Pool, mx.Config;

procedure HandleGetIni(const C: THttpServerContext;
  APool: TMxConnectionPool; AConfig: TMxConfig; ALogger: IMxLogger);

procedure HandleSetIni(const C: THttpServerContext;
  APool: TMxConnectionPool; AConfig: TMxConfig; ALogger: IMxLogger);

implementation

uses
  System.SysUtils, System.Classes, System.JSON, System.IniFiles, System.RegularExpressions,
  mx.Admin.Server;

type
  TSettingTier = (stEditable, stReadOnly, stSecret);

  TSettingDef = record
    Section: string;
    Key: string;
    Tier: TSettingTier;
    Pattern: string;  // allowed values, matched against the whole text
  end;

const
  PAT_TEXT    = '[^\x00-\x1F]+';
  PAT_BOOL    = '[01]';
  PAT_COUNT   = '[1-9]\d{0,5}';
  PAT_SMALL   = '[1-9]\d{0,3}';
  PAT_WEIGHT  = '0(\.\d+)?|1(\.0+)?';
  PAT_VERSION = '\d+(\.\d+)*';
  PAT_SHA256  = '[0-9A-Fa-f]{64}';
  // DefaultModel and SelfSlug end up in the command line of the AI batch
  PAT_MODEL   = '[A-Za-z0-9][A-Za-z0-9._:/@\[\]-]*';
  PAT_SLUG    = '[A-Za-z0-9][A-Za-z0-9._-]*';
  // Used inside an SQL list
  PAT_TYPES   = '[a-z_]+(,[a-z_]+)*';

  SETTINGS: array[0..49] of TSettingDef = (
    (Section: 'Database'; Key: 'Host'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Database'; Key: 'Port'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Database'; Key: 'Database'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Database'; Key: 'Username'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Database'; Key: 'Password'; Tier: stSecret; Pattern: ''),
    (Section: 'Database'; Key: 'PasswordEnc'; Tier: stSecret; Pattern: ''),
    (Section: 'Database'; Key: 'VendorHome'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Server'; Key: 'BindAddress'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Server'; Key: 'Port'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Server'; Key: 'MaxConnections'; Tier: stEditable; Pattern: PAT_SMALL),
    (Section: 'Server'; Key: 'SetupVersion'; Tier: stEditable; Pattern: PAT_VERSION),
    (Section: 'Server'; Key: 'SetupSha256'; Tier: stEditable; Pattern: PAT_SHA256),
    (Section: 'Server'; Key: 'SelfSlug'; Tier: stEditable; Pattern: PAT_SLUG),
    (Section: 'Server'; Key: 'MinProxyVersion'; Tier: stEditable; Pattern: PAT_VERSION),
    (Section: 'Server'; Key: 'Enforce'; Tier: stEditable; Pattern: PAT_BOOL),
    (Section: 'Limits'; Key: 'SessionTimeoutMinutes'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'Security'; Key: 'developer_acl_mode'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Security'; Key: 'AllowUrlApiKey'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Admin'; Key: 'admin_port'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Admin'; Key: 'AdminBindAddress'; Tier: stReadOnly; Pattern: ''),
    (Section: 'Logging'; Key: 'LogFile'; Tier: stEditable; Pattern: PAT_TEXT),
    (Section: 'Logging'; Key: 'LogLevel'; Tier: stEditable; Pattern: '(?i)(DEBUG|INFO|WARNING|ERROR)'),
    (Section: 'Prefetch'; Key: 'SessionWindow'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'AI'; Key: 'Enabled'; Tier: stEditable; Pattern: PAT_BOOL),
    (Section: 'AI'; Key: 'ApiKey'; Tier: stSecret; Pattern: ''),
    (Section: 'AI'; Key: 'ApiKeyEnc'; Tier: stSecret; Pattern: ''),
    (Section: 'AI'; Key: 'DefaultModel'; Tier: stEditable; Pattern: PAT_MODEL),
    (Section: 'AI'; Key: 'StaleDetectionEnabled'; Tier: stEditable; Pattern: PAT_BOOL),
    (Section: 'AI'; Key: 'ClaudeExePath'; Tier: stReadOnly; Pattern: ''),
    (Section: 'AI'; Key: 'ClaudeIntervalMinutes'; Tier: stEditable; Pattern: '\d{1,4}'),
    (Section: 'AI'; Key: 'BatchIntervalMinutes'; Tier: stEditable; Pattern: PAT_SMALL),
    (Section: 'AI'; Key: 'EmbeddingEnabled'; Tier: stEditable; Pattern: PAT_BOOL),
    (Section: 'AI'; Key: 'EmbeddingApiKey'; Tier: stSecret; Pattern: ''),
    (Section: 'AI'; Key: 'EmbeddingApiKeyEnc'; Tier: stSecret; Pattern: ''),
    (Section: 'AI'; Key: 'EmbeddingUrl'; Tier: stReadOnly; Pattern: ''),
    (Section: 'AI'; Key: 'EmbeddingModel'; Tier: stEditable; Pattern: PAT_MODEL),
    (Section: 'AI'; Key: 'EmbeddingDimensions'; Tier: stReadOnly; Pattern: ''),
    (Section: 'AI'; Key: 'EmbeddingMaxInputChars'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'AI'; Key: 'EmbeddingTimeoutMs'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'AI'; Key: 'EmbeddingDocTypes'; Tier: stEditable; Pattern: PAT_TYPES),
    (Section: 'AI'; Key: 'EmbeddingBatchSize'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'AI'; Key: 'SemanticWeight'; Tier: stEditable; Pattern: PAT_WEIGHT),
    (Section: 'AI'; Key: 'KeywordWeight'; Tier: stEditable; Pattern: PAT_WEIGHT),
    (Section: 'Fetch'; Key: 'AllowedCallers'; Tier: stEditable; Pattern: PAT_TEXT),
    (Section: 'SelfUpdate'; Key: 'Enabled'; Tier: stEditable; Pattern: PAT_BOOL),
    (Section: 'SelfUpdate'; Key: 'GithubRepo'; Tier: stReadOnly; Pattern: ''),
    (Section: 'SelfUpdate'; Key: 'CheckCacheMinutes'; Tier: stEditable; Pattern: '\d{1,6}'),
    (Section: 'SelfUpdate'; Key: 'OldFileRetentionHours'; Tier: stEditable; Pattern: '\d{1,6}'),
    (Section: 'SelfUpdate'; Key: 'MaxFinishRetries'; Tier: stEditable; Pattern: PAT_COUNT),
    (Section: 'SelfUpdate'; Key: 'MaxOldMirrors'; Tier: stEditable; Pattern: PAT_COUNT)
  );

function GetIniPath: string;
begin
  Result := ExtractFilePath(ParamStr(0)) + 'mxLoreMCP.ini';
end;

function FindSetting(const ASection, AKey: string;
  out ADef: TSettingDef): Boolean;
var
  I: Integer;
begin
  for I := Low(SETTINGS) to High(SETTINGS) do
    if SameText(SETTINGS[I].Section, ASection)
       and SameText(SETTINGS[I].Key, AKey) then
    begin
      ADef := SETTINGS[I];
      Exit(True);
    end;
  Result := False;
end;

function TierToString(ATier: TSettingTier): string;
begin
  case ATier of
    stSecret:   Result := 'secret';
    stReadOnly: Result := 'read_only';
  else          Result := 'editable';
  end;
end;

// =========================================================================
// GET /api/ini
// =========================================================================
procedure HandleGetIni(const C: THttpServerContext;
  APool: TMxConnectionPool; AConfig: TMxConfig; ALogger: IMxLogger);
var
  Ini: TIniFile;
  Sections, Keys: TStringList;
  IniPath, Value: string;
  Json, SectionsJson, SecObj, KeyObj: TJSONObject;
  UnusedJson: TJSONArray;
  Def: TSettingDef;
  I, J: Integer;
begin
  IniPath := GetIniPath;
  if not FileExists(IniPath) then
  begin
    ALogger.Log(mlError, '[IniEditor.Get] mxLoreMCP.ini not found at ' + IniPath);
    MxSendError(C, 500, 'ini_not_found');
    Exit;
  end;

  Json := TJSONObject.Create;
  try
    Json.AddPair('ini_path', IniPath);
    SectionsJson := TJSONObject.Create;
    Json.AddPair('sections', SectionsJson);
    UnusedJson := TJSONArray.Create;
    Json.AddPair('unused', UnusedJson);

    Sections := TStringList.Create;
    Keys     := TStringList.Create;
    Ini      := TIniFile.Create(IniPath);
    try
      SecObj := nil;
      for I := Low(SETTINGS) to High(SETTINGS) do
      begin
        Def := SETTINGS[I];
        // SETTINGS is grouped by section
        if (I = Low(SETTINGS)) or (Def.Section <> SETTINGS[I - 1].Section) then
        begin
          SecObj := TJSONObject.Create;
          SectionsJson.AddPair(Def.Section, SecObj);
        end;
        Value := Ini.ReadString(Def.Section, Def.Key, '');
        KeyObj := TJSONObject.Create;
        SecObj.AddPair(Def.Key, KeyObj);
        KeyObj.AddPair('is_set', TJSONBool.Create(Value <> ''));
        if (Def.Tier = stSecret) and (Value <> '') then
          Value := '***';
        KeyObj.AddPair('value', Value);
        KeyObj.AddPair('tier', TierToString(Def.Tier));
        KeyObj.AddPair('editable', TJSONBool.Create(Def.Tier = stEditable));
      end;

      // Names only: an unknown key could hold anything, also a mistyped secret
      Ini.ReadSections(Sections);
      for I := 0 to Sections.Count - 1 do
      begin
        Keys.Clear;
        Ini.ReadSection(Sections[I], Keys);
        for J := 0 to Keys.Count - 1 do
          if not FindSetting(Sections[I], Keys[J], Def) then
            UnusedJson.Add('[' + Sections[I] + '] ' + Keys[J]);
      end;
    finally
      Ini.Free;
      Sections.Free;
      Keys.Free;
    end;

    MxSendJson(C, 200, Json);
  finally
    Json.Free;
  end;
end;

// =========================================================================
// PUT /api/ini   body: {"section":"...", "key":"...", "value":"..."}
// =========================================================================
procedure HandleSetIni(const C: THttpServerContext;
  APool: TMxConnectionPool; AConfig: TMxConfig; ALogger: IMxLogger);
var
  Body, Resp: TJSONObject;
  Ini: TIniFile;
  IniPath, Section, Key, Value: string;
  Def: TSettingDef;
  V: TJSONValue;
begin
  Body := MxParseBody(C);
  if Body = nil then
  begin
    MxSendError(C, 400, 'invalid_body');
    Exit;
  end;
  try
    Section := Body.GetValue<string>('section', '');
    Key := Body.GetValue<string>('key', '');
    if (Trim(Section) = '') or (Trim(Key) = '') then
    begin
      MxSendError(C, 400, 'missing_section_or_key');
      Exit;
    end;

    // An empty value removes the entry, so a missing one must not pass as empty
    V := Body.GetValue('value');
    if not (V is TJSONString) then
    begin
      MxSendError(C, 400, 'missing_value');
      Exit;
    end;
    Value := Trim(V.Value);

    if not FindSetting(Section, Key, Def) then
    begin
      MxSendError(C, 400, 'unknown_setting');
      Exit;
    end;
    Section := Def.Section;
    Key := Def.Key;

    case Def.Tier of
      stSecret:
      begin
        ALogger.Log(mlWarning, Format('[IniEditor.Put] Rejected secret key: [%s] %s',
          [Section, Key]));
        MxSendError(C, 403, 'secret_key_not_editable_via_ui');
        Exit;
      end;
      stReadOnly:
      begin
        ALogger.Log(mlWarning, Format('[IniEditor.Put] Rejected high-impact infra key: [%s] %s',
          [Section, Key]));
        MxSendError(C, 403, 'high_impact_infra_not_editable_via_ui');
        Exit;
      end;
    end;

    if (Value <> '') and
       not TRegEx.IsMatch(Value, '\A(?:' + Def.Pattern + ')\z') then
    begin
      MxSendError(C, 400, 'invalid_value');
      Exit;
    end;

    IniPath := GetIniPath;
    if not FileExists(IniPath) then
    begin
      MxSendError(C, 500, 'ini_not_found');
      Exit;
    end;

    // Atomic-write: TIniFile.UpdateFile already persists to disk on Free;
    // write to live path directly (TIniFile handles retry internally).
    // For extra safety on Windows we could copy to temp, write, then replace,
    // but the ini is small and corruption risk during boot-free edit is low.
    Ini := TIniFile.Create(IniPath);
    try
      // Empty = back to the built-in default. An empty entry would not do that:
      // ReadString returns '' for it instead of the default.
      if Value = '' then
        Ini.DeleteKey(Section, Key)
      else
        Ini.WriteString(Section, Key, Value);
      Ini.UpdateFile;
    finally
      Ini.Free;
    end;

    ALogger.Log(mlInfo, Format('[IniEditor.Put] [%s] %s = <%d chars>',
      [Section, Key, Length(Value)]));

    Resp := TJSONObject.Create;
    try
      Resp.AddPair('ok', TJSONBool.Create(True));
      Resp.AddPair('section', Section);
      Resp.AddPair('key', Key);
      Resp.AddPair('restart_required', TJSONBool.Create(True));
      MxSendJson(C, 200, Resp);
    finally
      Resp.Free;
    end;
  finally
    Body.Free;
  end;
end;

end.
