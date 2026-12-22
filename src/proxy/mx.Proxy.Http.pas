unit mx.Proxy.Http;

interface

uses
  System.SysUtils, System.Classes, System.JSON,
  System.Net.HttpClient, System.Net.URLClient, System.NetConsts,
  System.Generics.Collections, System.Diagnostics,
  mx.Proxy.Log, mx.Proxy.Config;

type
  TMxProxyHttpClient = class
  private
    FUrl: string;
    FApiKey: string;
    FConnectionTimeout: Integer;
    FReadTimeout: Integer;
    FSessionId: string;
    FProtocolVersion: string;
    FBodyStarted: Boolean; // the current request has begun to send its body
    FClient: THTTPClient;
    function BuildErrorResponse(const AId: TJSONValue;
      ACode: Integer; const AMessage: string): string;
    function ParseSSEData(const AResponseBody: string): TArray<string>;
    function GetResponseHeader(const AResponse: IHTTPResponse;
      const AName: string): string;
    function ResponseLines(const AResponse: IHTTPResponse): TArray<string>;
    procedure RememberVersion(const AResponses: TArray<string>);
    procedure SetProtocolHeader(AEnabled: Boolean);
    function IsNotSent(E: Exception): Boolean;
    function ReInitialize: Boolean;
    function TryReInitialize: Boolean;
  public
    constructor Create(const AUrl, AApiKey: string;
      AConnectionTimeout, AReadTimeout: Integer);
    destructor Destroy; override;
    function Forward(const AJsonRpcLine: string;
      out ANewSessionId: string): TArray<string>;
    property SessionId: string read FSessionId write FSessionId;
    // Negotiated by the last initialize, '' = none yet. The client object lives
    // for one line only, so the owner carries the value from line to line.
    property ProtocolVersion: string read FProtocolVersion write FProtocolVersion;
  end;

implementation

const
  // A server restart keeps the port closed for about 20 to 40 seconds.
  CONNECT_WAIT_MS = 45000;
  // Claude Code gives a server 30 seconds to start; stay below that.
  CONNECT_WAIT_INIT_MS = 20000;

  // Requested by ReInitialize when nothing was negotiated before.
  FALLBACK_PROTOCOL_VERSION = '2024-11-05';

  ERR_WINHTTP_TIMEOUT = 12002;
  ERR_WINHTTP_NAME_NOT_RESOLVED = 12007;
  ERR_WINHTTP_CANNOT_CONNECT = 12029;

// The RTL exception carries the WinHTTP code only in its text, as '(12029)'
// (SNetHttpClientSendError). The text around it is localized, the code is not.
function WinHttpErrorCode(const AMessage: string): Integer;
var
  P, Q: Integer;
begin
  Result := 0;
  P := Pos('(', AMessage);
  if P = 0 then
    Exit;
  Q := Pos(')', AMessage, P);
  if Q > P then
    Result := StrToIntDef(Copy(AMessage, P + 1, Q - P - 1), 0);
end;

// True when the error proves that the request never left this machine, so
// repeating it cannot execute it twice. A timeout means that only while the body
// has not been started: then it was the connection that timed out.
function TMxProxyHttpClient.IsNotSent(E: Exception): Boolean;
var
  Code: Integer;
begin
  Code := WinHttpErrorCode(E.Message);
  Result := (E is ENetHTTPClientException) and
    ((Code = ERR_WINHTTP_CANNOT_CONNECT) or
     (Code = ERR_WINHTTP_NAME_NOT_RESOLVED) or
     ((Code = ERR_WINHTTP_TIMEOUT) and not FBodyStarted));
end;

constructor TMxProxyHttpClient.Create(const AUrl, AApiKey: string;
  AConnectionTimeout, AReadTimeout: Integer);
begin
  inherited Create;
  FUrl := AUrl;
  FApiKey := AApiKey;
  FConnectionTimeout := AConnectionTimeout;
  FReadTimeout := AReadTimeout;
  FClient := THTTPClient.Create;
  FClient.ConnectionTimeout := FConnectionTimeout;
  FClient.ResponseTimeout := FReadTimeout;
  // Identity headers never change per process: set once, they ride along on
  // every Post of this client (initialize, initialized, Forward).
  if MxProxyDeviceId <> '' then
    FClient.CustomHeaders['X-Device-Id'] := MxProxyDeviceId;
  FClient.CustomHeaders['X-Proxy-Version'] := MXPROXY_VERSION;
  // Called for the first time right before the first body byte is written.
  FClient.SendDataCallBack :=
    procedure(const Sender: TObject; AContentLength, AWriteCount: Int64;
      var AAbort: Boolean)
    begin
      FBodyStarted := True;
    end;
end;

destructor TMxProxyHttpClient.Destroy;
begin
  FClient.Free;
  inherited;
end;

function TMxProxyHttpClient.BuildErrorResponse(const AId: TJSONValue;
  ACode: Integer; const AMessage: string): string;
var
  Resp, Err: TJSONObject;
begin
  Resp := TJSONObject.Create;
  try
    Resp.AddPair('jsonrpc', '2.0');
    if (AId <> nil) and not (AId is TJSONNull) then
      Resp.AddPair('id', AId.Clone as TJSONValue)
    else
      Resp.AddPair('id', TJSONNull.Create);
    Err := TJSONObject.Create;
    Err.AddPair('code', TJSONNumber.Create(ACode));
    Err.AddPair('message', AMessage);
    Resp.AddPair('error', Err);
    Result := Resp.ToJSON;
  finally
    Resp.Free;
  end;
end;

function TMxProxyHttpClient.ParseSSEData(const AResponseBody: string): TArray<string>;
var
  Lines: TArray<string>;
  I: Integer;
  CurrentData: string;
  ResultList: TList<string>;
  Line: string;
begin
  ResultList := TList<string>.Create;
  try
    Lines := AResponseBody.Split([#10]);
    CurrentData := '';
    for I := 0 to High(Lines) do
    begin
      Line := Lines[I].TrimRight([#13]);
      if Line.StartsWith('data:') then
      begin
        if CurrentData <> '' then
          CurrentData := CurrentData + #10 + Line.Substring(5).TrimLeft
        else
          CurrentData := Line.Substring(5).TrimLeft;
      end
      else if (Line = '') and (CurrentData <> '') then
      begin
        ResultList.Add(CurrentData);
        CurrentData := '';
      end;
      // event:, id:, retry: — ignorieren
    end;
    if CurrentData <> '' then
      ResultList.Add(CurrentData);
    Result := ResultList.ToArray;
  finally
    ResultList.Free;
  end;
end;

function TMxProxyHttpClient.GetResponseHeader(const AResponse: IHTTPResponse;
  const AName: string): string;
var
  Header: TNameValuePair;
begin
  Result := '';
  for Header in AResponse.Headers do
    if SameText(Header.Name, AName) then
      Exit(Header.Value);
end;

function TMxProxyHttpClient.ResponseLines(
  const AResponse: IHTTPResponse): TArray<string>;
var
  Body: string;
begin
  // The RTL returns a body that was cut off by a lost connection without an
  // error, so compare it with the announced length.
  if (AResponse.ContentStream <> nil) and
     (AResponse.ContentStream.Size < AResponse.ContentLength) then
    raise ENetHTTPResponseException.CreateFmt(
      'Response cut off after %d of %d bytes',
      [AResponse.ContentStream.Size, AResponse.ContentLength]);
  Body := AResponse.ContentAsString(TEncoding.UTF8);
  if AResponse.MimeType.ToLower.Contains('text/event-stream') then
    Result := ParseSSEData(Body)
  else
    Result := TArray<string>.Create(Body);
end;

// Takes result.protocolVersion from an initialize response. Only a plain
// date-like value is accepted, because it goes into a request header.
procedure TMxProxyHttpClient.RememberVersion(const AResponses: TArray<string>);
var
  Line, Version: string;
  Parsed: TJSONValue;
  C: Char;
  Valid: Boolean;
begin
  for Line in AResponses do
  begin
    Version := '';
    Parsed := TJSONObject.ParseJSONValue(Line);
    try
      if Parsed is TJSONObject then
        Version := Parsed.GetValue<string>('result.protocolVersion', '');
    finally
      Parsed.Free;
    end;
    Valid := (Version <> '') and (Length(Version) <= 32);
    for C in Version do
      if not CharInSet(C, ['0'..'9', '-']) then
        Valid := False;
    if Valid then
    begin
      FProtocolVersion := Version;
      Exit;
    end;
  end;
end;

// MCP-Protocol-Version goes on every request except initialize, once a version
// is negotiated. Deleted instead of set to '', which would send an empty header.
procedure TMxProxyHttpClient.SetProtocolHeader(AEnabled: Boolean);
begin
  if AEnabled and (FProtocolVersion <> '') then
    FClient.CustomHeaders['MCP-Protocol-Version'] := FProtocolVersion
  else
    FClient.CustHeaders.Delete('MCP-Protocol-Version');
end;

function TMxProxyHttpClient.ReInitialize: Boolean;
var
  InitBody, NotifBody: TStringStream;
  Response: IHTTPResponse;
  NewSid, Version: string;
begin
  Result := False;
  Log('INFO: Re-Initialize MCP session...');
  Version := FProtocolVersion;
  if Version = '' then
    Version := FALLBACK_PROTOCOL_VERSION;

  // Schritt 1: initialize Request
  InitBody := TStringStream.Create(
    '{"jsonrpc":"2.0","id":"_reinit","method":"initialize","params":{' +
    '"protocolVersion":"' + Version + '","capabilities":{},' +
    '"clientInfo":{"name":"mxMCPProxy","version":"' + MXPROXY_VERSION + '"}}}',
    TEncoding.UTF8);
  try
    FClient.CustomHeaders['Content-Type'] := 'application/json';
    FClient.CustomHeaders['Authorization'] := 'Bearer ' + FApiKey;
    FClient.CustomHeaders['Accept'] := 'application/json, text/event-stream';
    FClient.CustomHeaders['Mcp-Session-Id'] := '';
    SetProtocolHeader(False);

    Response := FClient.Post(FUrl, InitBody);
    if not (Response.StatusCode in [200, 201, 202]) then
    begin
      Log('ERROR: Re-Initialize failed: HTTP ' +
        IntToStr(Response.StatusCode));
      Exit;
    end;

    NewSid := GetResponseHeader(Response, 'Mcp-Session-Id');
    if NewSid <> '' then
      FSessionId := NewSid;
    RememberVersion(ResponseLines(Response));
  finally
    InitBody.Free;
  end;

  // Schritt 2: initialized Notification
  NotifBody := TStringStream.Create(
    '{"jsonrpc":"2.0","method":"notifications/initialized"}',
    TEncoding.UTF8);
  try
    FClient.CustomHeaders['Content-Type'] := 'application/json';
    FClient.CustomHeaders['Authorization'] := 'Bearer ' + FApiKey;
    if FSessionId <> '' then
      FClient.CustomHeaders['Mcp-Session-Id'] := FSessionId;
    SetProtocolHeader(True);

    try
      FClient.Post(FUrl, NotifBody);
    except
      on E: Exception do
        Log('WARN: initialized notification failed: ' + E.Message);
    end;
    // Notification hat keine Response — ignorieren
  finally
    NotifBody.Free;
  end;

  Log('INFO: Re-Initialize OK, neue Session: ' + FSessionId);
  Result := True;
end;

// A failure in here must not look like a failure of the forwarded request: that
// one was already answered with HTTP 400/404.
function TMxProxyHttpClient.TryReInitialize: Boolean;
begin
  try
    Result := ReInitialize;
  except
    on E: Exception do
    begin
      Log('ERROR: Re-Initialize failed: ' + E.Message);
      Result := False;
    end;
  end;
end;

function TMxProxyHttpClient.Forward(const AJsonRpcLine: string;
  out ANewSessionId: string): TArray<string>;
var
  RequestBody: TStringStream;
  Response: IHTTPResponse;
  RequestId: TJSONValue;
  ParsedReq: TJSONObject;
  Method: string;
  Elapsed: TStopwatch;
  WaitMs: Int64;
  Waiting: Boolean;       // server is down, repeating until WaitMs is over
  Resent: Boolean;        // repeated once after a lost connection
  Reinitialized: Boolean; // repeated once after HTTP 400/404
begin
  LogDebug('[http] Forward entry. len=' + IntToStr(Length(AJsonRpcLine))
      + ' session=' + FSessionId);
  ANewSessionId := '';
  SetLength(Result, 0);

  RequestId := nil;
  ParsedReq := nil;
  Method := '';
  try
    ParsedReq := TJSONObject.ParseJSONValue(AJsonRpcLine) as TJSONObject;
    if ParsedReq <> nil then
    begin
      RequestId := ParsedReq.GetValue('id');
      Method := ParsedReq.GetValue<string>('method', '');
    end;
  except
    // Parse-Fehler: RequestId bleibt nil
  end;

  WaitMs := CONNECT_WAIT_MS;
  if Method = 'initialize' then
    WaitMs := CONNECT_WAIT_INIT_MS;
  Elapsed := TStopwatch.StartNew;
  Waiting := False;
  Resent := False;
  Reinitialized := False;

  try
    while True do
    begin
      RequestBody := TStringStream.Create(AJsonRpcLine, TEncoding.UTF8);
      try
        try
          FClient.CustomHeaders['Content-Type'] := 'application/json';
          FClient.CustomHeaders['Authorization'] := 'Bearer ' + FApiKey;
          FClient.CustomHeaders['Accept'] := 'application/json, text/event-stream';
          if FSessionId <> '' then
            FClient.CustomHeaders['Mcp-Session-Id'] := FSessionId
          else
            FClient.CustomHeaders['Mcp-Session-Id'] := '';
          SetProtocolHeader(Method <> 'initialize');

          FBodyStarted := False;
          Response := FClient.Post(FUrl, RequestBody);

          if Waiting then
          begin
            Log('INFO: Server reachable again after ' +
              IntToStr(Elapsed.ElapsedMilliseconds div 1000) + 's');
            Waiting := False;
          end;

          ANewSessionId := GetResponseHeader(Response, 'Mcp-Session-Id');

          case Response.StatusCode of
            200, 201, 202:
              begin
                Result := ResponseLines(Response);
                if Method = 'initialize' then
                  RememberVersion(Result);
                Break;
              end;
            401, 403:
              begin
                SetLength(Result, 1);
                Result[0] := BuildErrorResponse(RequestId, -32001, 'Authentication failed');
                Break;
              end;
            400, 404:
              begin
                if not Reinitialized then
                begin
                  // Stale Session oder Server-Restart: Re-Initialize
                  Reinitialized := True;
                  if TryReInitialize then
                  begin
                    ANewSessionId := FSessionId; // Neue Session an Core melden
                    Log('INFO: Re-Initialize erfolgreich, retry mit neuer Session');
                    Continue;
                  end;
                end;
                SetLength(Result, 1);
                Result[0] := BuildErrorResponse(RequestId, -32002,
                  Format('Server error: HTTP %d', [Response.StatusCode]));
                Break;
              end;
          else
            begin
              SetLength(Result, 1);
              Result[0] := BuildErrorResponse(RequestId, -32002,
                Format('Server error: HTTP %d', [Response.StatusCode]));
              Break;
            end;
          end;
        except
          on E: Exception do
          begin
            SetLength(Result, 1);
            if IsNotSent(E) then
            begin
              if Elapsed.ElapsedMilliseconds < WaitMs then
              begin
                if not Waiting then
                  Log('WARN: Server not reachable, retrying for up to ' +
                    IntToStr(WaitMs div 1000) + 's: ' + E.Message);
                Waiting := True;
                Sleep(1000);
                Continue;
              end;
              Log('ERROR: Server not reachable, giving up: ' + E.Message);
              Result[0] := BuildErrorResponse(RequestId, -32000, 'MCP server unreachable');
              Break;
            end;
            if (E is ENetHTTPClientException) or (E is ENetHTTPResponseException) then
            begin
              // The request may have reached the server. A tool call can write,
              // so it is not repeated (RFC 9110, 9.2.2); all other MCP methods
              // can be repeated safely.
              if (Method <> 'tools/call') and not Resent then
              begin
                Log('WARN: Connection lost, retry in 1s: ' + E.Message);
                Resent := True;
                Sleep(1000);
                Continue;
              end;
              Log('ERROR: Connection lost, not repeated: ' + E.Message);
              Result[0] := BuildErrorResponse(RequestId, -32000,
                'Connection to the MCP server lost. The request may have been ' +
                'executed - check before repeating it.');
              Break;
            end;
            Result[0] := BuildErrorResponse(RequestId, -32603, E.Message);
            Break;
          end;
        end;
      finally
        RequestBody.Free;
      end;
    end;
  finally
    ParsedReq.Free;
  end;
  LogDebug('[http] Forward return. result_count=' + IntToStr(Length(Result))
      + ' newSessionId=' + ANewSessionId);
end;

end.
