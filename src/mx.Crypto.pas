unit mx.Crypto;

interface

uses
  System.SysUtils;

/// <summary>
///   PBKDF2-HMAC-SHA256 key derivation and verification.
///   Hash format: pbkdf2:iterations:salt_hex:hash_hex
/// </summary>

/// <summary>Hashes a raw key using PBKDF2-HMAC-SHA256 with random salt</summary>
function MxHashKey(const ARawKey: string): string;

/// <summary>Verifies a raw key against a stored hash (PBKDF2 or legacy SHA256)</summary>
function MxVerifyKey(const ARawKey, AStoredHash: string): Boolean;

/// <summary>Returns True if hash uses PBKDF2 format</summary>
function MxIsPBKDF2(const AHash: string): Boolean;

/// <summary>
///   Constant-time byte comparison. Always iterates over all bytes to avoid
///   revealing information via timing side-channel. Returns False immediately
///   if lengths differ (length disclosure is acceptable for fixed-size tokens).
/// </summary>
function ConstantTimeEqualBytes(const A, B: TBytes): Boolean;

/// <summary>
///   Constant-time string comparison (UTF-8 bytes). Use for invite tokens,
///   API keys, HMACs — any secret where timing leaks must be prevented.
/// </summary>
function ConstantTimeEqualStrings(const A, B: string): Boolean;

/// <summary>
///   Generates AByteCount cryptographically secure random bytes and returns
///   them as a lowercase hex string (length = AByteCount * 2). Uses Windows
///   BCryptGenRandom (BCRYPT_USE_SYSTEM_PREFERRED_RNG). Raises on failure —
///   callers must not fall back to non-CSPRNG.
/// </summary>
function MxGenerateRandomHex(AByteCount: Integer): string;

/// <summary>
///   PBKDF2-HMAC-SHA256 key derivation exposed for non-password-hashing callers
///   (e.g. FR#3896 Project Export/Import bundle key derivation). Callers pick
///   iteration count and output length explicitly. For password storage prefer
///   MxHashKey which owns its policy constants.
/// </summary>
function MxDeriveKey(const ASecret: string; const ASalt: TBytes;
  AIterations, AKeyLen: Integer): TBytes;

/// <summary>
///   Verifies an ECDSA P-256 signature (64 bytes, r and s) over the SHA-256 of
///   AData. APublicBlob is a CNG ECCPUBLICBLOB (72 bytes, magic ECS1). Returns
///   False for anything that is not a valid signature, never raises for it.
/// </summary>
function MxVerifyEcdsaP256(const AData, ASignature, APublicBlob: TBytes): Boolean;

implementation

uses
  System.Hash, System.NetEncoding, Winapi.Windows;

const
  BCRYPT_USE_SYSTEM_PREFERRED_RNG = $00000002;
  BCRYPT_ALG_HANDLE_HMAC_FLAG     = $00000008;

function BCryptGenRandom(hAlgorithm: Pointer; pbBuffer: PByte;
  cbBuffer: ULONG; dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptOpenAlgorithmProvider(var phAlgorithm: Pointer;
  pszAlgId, pszImplementation: PWideChar; dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptCloseAlgorithmProvider(hAlgorithm: Pointer;
  dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptDeriveKeyPBKDF2(hPrf: Pointer; pbPassword: PByte;
  cbPassword: ULONG; pbSalt: PByte; cbSalt: ULONG; cIterations: UInt64;
  pbDerivedKey: PByte; cbDerivedKey: ULONG; dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptImportKeyPair(hAlgorithm, hImportKey: Pointer;
  pszBlobType: PWideChar; var phKey: Pointer; pbInput: PByte; cbInput: ULONG;
  dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptVerifySignature(hKey, pPaddingInfo: Pointer; pbHash: PByte;
  cbHash: ULONG; pbSignature: PByte; cbSignature: ULONG; dwFlags: ULONG): Integer;
  stdcall; external 'bcrypt.dll';

function BCryptDestroyKey(hKey: Pointer): Integer;
  stdcall; external 'bcrypt.dll';

const
  PBKDF2_ITERATIONS = 100000;
  PBKDF2_SALT_LEN   = 16;  // 16 bytes = 128 bit
  PBKDF2_KEY_LEN    = 32;  // 32 bytes = 256 bit
  PBKDF2_PREFIX     = 'pbkdf2:';

function BytesToHex(const ABytes: TBytes): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(ABytes) do
    Result := Result + IntToHex(ABytes[I], 2);
  Result := LowerCase(Result);
end;

function HexToBytes(const AHex: string): TBytes;
var
  I: Integer;
begin
  SetLength(Result, Length(AHex) div 2);
  for I := 0 to High(Result) do
    Result[I] := StrToInt('$' + Copy(AHex, I * 2 + 1, 2));
end;

function RandomSalt(ALen: Integer): TBytes;
var
  Status: Integer;
begin
  SetLength(Result, ALen);
  Status := BCryptGenRandom(nil, @Result[0], ALen,
    BCRYPT_USE_SYSTEM_PREFERRED_RNG);
  if Status <> 0 then
    raise Exception.CreateFmt(
      'RandomSalt: BCryptGenRandom failed (NTSTATUS 0x%.8x)', [Status]);
end;

// PBKDF2-HMAC-SHA256 (RFC 8018) computed by Windows CNG. A pure Delphi loop over
// THashSHA2 gives the same result but does not scale: parallel logins took as
// long as if they had run one after the other.
function PBKDF2_SHA256(const APassword, ASalt: TBytes;
  AIterations, AKeyLen: Integer): TBytes;
var
  Alg: Pointer;
  Status: Integer;
begin
  Alg := nil;
  Status := BCryptOpenAlgorithmProvider(Alg, 'SHA256', nil,
    BCRYPT_ALG_HANDLE_HMAC_FLAG);
  if Status <> 0 then
    raise Exception.CreateFmt(
      'PBKDF2: BCryptOpenAlgorithmProvider failed (NTSTATUS 0x%.8x)', [Status]);
  try
    SetLength(Result, AKeyLen);
    Status := BCryptDeriveKeyPBKDF2(Alg, PByte(APassword), Length(APassword),
      PByte(ASalt), Length(ASalt), AIterations, PByte(Result), AKeyLen, 0);
    if Status <> 0 then
      raise Exception.CreateFmt(
        'PBKDF2: BCryptDeriveKeyPBKDF2 failed (NTSTATUS 0x%.8x)', [Status]);
  finally
    BCryptCloseAlgorithmProvider(Alg, 0);
  end;
end;

function MxIsPBKDF2(const AHash: string): Boolean;
begin
  Result := AHash.StartsWith(PBKDF2_PREFIX, True);
end;

function MxDeriveKey(const ASecret: string; const ASalt: TBytes;
  AIterations, AKeyLen: Integer): TBytes;
var
  SecretBytes: TBytes;
begin
  if AIterations <= 0 then
    raise Exception.Create('MxDeriveKey: iterations must be > 0');
  if AKeyLen <= 0 then
    raise Exception.Create('MxDeriveKey: key length must be > 0');
  if Length(ASalt) = 0 then
    raise Exception.Create('MxDeriveKey: salt must not be empty');

  SecretBytes := TEncoding.UTF8.GetBytes(ASecret);
  Result := PBKDF2_SHA256(SecretBytes, ASalt, AIterations, AKeyLen);
end;

function MxVerifyEcdsaP256(const AData, ASignature, APublicBlob: TBytes): Boolean;
const
  ECDSA_P256_BLOB_LEN      = 72;
  ECDSA_P256_SIGNATURE_LEN = 64;
var
  Hasher: THashSHA2;
  Hash: TBytes;
  Alg, Key: Pointer;
  Status: Integer;
begin
  Result := False;
  if (Length(AData) = 0) or (Length(ASignature) <> ECDSA_P256_SIGNATURE_LEN)
     or (Length(APublicBlob) <> ECDSA_P256_BLOB_LEN) then
    Exit;

  Hasher := THashSHA2.Create;  // SHA-256
  Hasher.Update(AData, Length(AData));
  Hash := Hasher.HashAsBytes;

  Alg := nil;
  Status := BCryptOpenAlgorithmProvider(Alg, 'ECDSA_P256', nil, 0);
  if Status <> 0 then
    raise Exception.CreateFmt(
      'ECDSA: BCryptOpenAlgorithmProvider failed (NTSTATUS 0x%.8x)', [Status]);
  try
    Key := nil;
    if BCryptImportKeyPair(Alg, nil, 'ECCPUBLICBLOB', Key, PByte(APublicBlob),
         Length(APublicBlob), 0) <> 0 then
      Exit;
    try
      Result := BCryptVerifySignature(Key, nil, PByte(Hash), Length(Hash),
        PByte(ASignature), Length(ASignature), 0) = 0;
    finally
      BCryptDestroyKey(Key);
    end;
  finally
    BCryptCloseAlgorithmProvider(Alg, 0);
  end;
end;

function MxHashKey(const ARawKey: string): string;
var
  Salt, DerivedKey, KeyBytes: TBytes;
begin
  Salt := RandomSalt(PBKDF2_SALT_LEN);
  KeyBytes := TEncoding.UTF8.GetBytes(ARawKey);
  DerivedKey := PBKDF2_SHA256(KeyBytes, Salt, PBKDF2_ITERATIONS, PBKDF2_KEY_LEN);
  Result := PBKDF2_PREFIX + IntToStr(PBKDF2_ITERATIONS) + ':' +
    BytesToHex(Salt) + ':' + BytesToHex(DerivedKey);
end;

function MxVerifyKey(const ARawKey, AStoredHash: string): Boolean;
var
  Parts: TArray<string>;
  Iterations: Integer;
  Salt, StoredKey, ComputedKey, KeyBytes: TBytes;
  ComputedSHA256: string;
begin
  if MxIsPBKDF2(AStoredHash) then
  begin
    // Format: pbkdf2:iterations:salt_hex:hash_hex
    Parts := AStoredHash.Substring(Length(PBKDF2_PREFIX)).Split([':']);
    if Length(Parts) <> 3 then
      Exit(False);

    Iterations := StrToIntDef(Parts[0], 0);
    if Iterations <= 0 then
      Exit(False);

    Salt := HexToBytes(Parts[1]);
    StoredKey := HexToBytes(Parts[2]);
    if Length(StoredKey) = 0 then
      Exit(False);
    KeyBytes := TEncoding.UTF8.GetBytes(ARawKey);
    ComputedKey := PBKDF2_SHA256(KeyBytes, Salt, Iterations, Length(StoredKey));

    Result := ConstantTimeEqualBytes(ComputedKey, StoredKey);
  end
  else
  begin
    // Legacy: plain SHA256. Normalize both sides to lowercase hex, then
    // compare in constant time to prevent timing side-channel on login.
    ComputedSHA256 := LowerCase(THashSHA2.GetHashString(ARawKey, SHA256));
    Result := ConstantTimeEqualStrings(ComputedSHA256, LowerCase(AStoredHash));
  end;
end;

function ConstantTimeEqualBytes(const A, B: TBytes): Boolean;
var
  I: Integer;
  Diff: Byte;
begin
  // Length disclosure is acceptable — token lengths are fixed or public.
  if Length(A) <> Length(B) then
    Exit(False);
  Diff := 0;
  for I := 0 to High(A) do
    Diff := Diff or (A[I] xor B[I]);
  Result := (Diff = 0);
end;

function ConstantTimeEqualStrings(const A, B: string): Boolean;
var
  BytesA, BytesB: TBytes;
begin
  BytesA := TEncoding.UTF8.GetBytes(A);
  BytesB := TEncoding.UTF8.GetBytes(B);
  Result := ConstantTimeEqualBytes(BytesA, BytesB);
end;

function MxGenerateRandomHex(AByteCount: Integer): string;
var
  Buf: TBytes;
  Status: Integer;
begin
  if AByteCount <= 0 then
    raise EArgumentException.Create('MxGenerateRandomHex: byte count must be > 0');
  SetLength(Buf, AByteCount);
  Status := BCryptGenRandom(nil, @Buf[0], AByteCount,
    BCRYPT_USE_SYSTEM_PREFERRED_RNG);
  if Status <> 0 then
    raise Exception.CreateFmt(
      'MxGenerateRandomHex: BCryptGenRandom failed (NTSTATUS 0x%.8x)', [Status]);
  Result := BytesToHex(Buf);
end;

end.
