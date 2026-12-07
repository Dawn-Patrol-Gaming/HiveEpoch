unit common;

interface

uses System.Classes, System.DateUtils, System.IOUtils, System.SysUtils, System.UITypes, System.SyncObjs, System.AnsiStrings, Winapi.Windows;

type
  { orig hive - Poco::Message::Priority, same ordering so comparisons work }
  THiveLogLevel = (
    hlNone = 0,
    hlFatal = 1,
    hlCritical = 2,
    hlError = 3,
    hlWarning = 4,
    hlNotice = 5,
    hlInformation = 6,
    hlDebug = 7,
    hlTrace = 8
    );

var
  AppDir: string = '';
  DLLPath: string = '';
  DLLFullPath: string = '';
  DLLName: string = '';
  DLLVersion: string = '';
  DebugLog: boolean = false;
  LogCriticalSection: TCriticalSection;
  { hive-side logging. Globals rather than an object: there is one DLL, one log
    file and one level, and making it an owned object meant an abandoned worker
    thread could outlive its own logger. }
  HiveLogLevel: THiveLogLevel = hlInformation;
  HiveLogName: string = '';
  //HiveExt.ini, so [Logger] Level can be changed on a running server - see RefreshLogLevel
  HiveIniPath: string = '';

function CleanString(AValue: string): string;
function ExcludeTrailingPathDelimiter(TheString: string): string;
function MakeFileName(TheRoot, TheFile: string): string;
function GetConfigDir: string;
function GetDLLFullPath: string;
function GetDLLVersion(const FileName: string): string;
procedure LogIt(TheMsg: string; TheFile: string = '');

{ hive logging - level filter plus HiveExt's "Source: [Level] Msg" shape, then
  straight to LogIt. Source is the orig hive Poco logger name, "HiveExt" or
  "Database". }
function LogAccepts(Level: THiveLogLevel): Boolean;
procedure HiveLog(Level: THiveLogLevel; const Source, Msg: string);
//orig hive - Poco::Logger::parseLevel names. Unknown text falls back to Default.
function ParseHiveLogLevel(const S: string; Default: THiveLogLevel): THiveLogLevel;
function HiveLogLevelName(Level: THiveLogLevel): string;
{ Re-reads [Logger] Level from HiveIniPath on every request, so debug can be switched on without a
  restart. ~30 us a call. Arma's thread only - the worker just reads the result. }
procedure RefreshLogLevel;

//strictly for hive, in case weird values are in ini files for hive
function ReadIniBool(AValue: string; Default: Boolean): Boolean;

procedure RVExtension(toArma: PAnsiChar; outputSize: Integer; fromArma: PAnsiChar); stdcall; export;

{ Is this callExtension payload for the hive rather than dzfunctions?

  The hive's own rule is that the first parsed parameter must be exactly
  "CHILD", and its grammar skips leading whitespace, so this matches that
  without needing to parse. Deliberately stricter than a bare pos('CHILD',..),
  which would also catch a dzfunctions call that merely mentioned it. }
function IsHiveRequest(const Request: AnsiString): Boolean;

{ Single entry point for the hive side. Creates and starts the datamodule on
  first use, the way HiveExt builds gApp on its first call, and tears it down
  again after a successful CHILD:400. Returns '' when nothing should be written
  back to Arma. }
function HiveCallExtension(const Request: AnsiString; OutputSize: Integer): AnsiString;

implementation

uses System.IniFiles, dmhive, dmcustom;

function CleanString(AValue: string): string;
var
  I, AChar: Integer;
begin
  Result := AValue;
  for I := 1 to Length(Result) do
  begin
    AChar := Ord(Result[I]);
    if ((AChar < 32) or (AChar > 126)) and (AChar <> 13) and (AChar <> 10) then
      Result[I] := '?';
  end;
end;

function ExcludeTrailingPathDelimiter(TheString: string): string;
begin
  if copy(TheString, length(TheString), 1) = '\' then
    Result := copy(TheString, 1, length(TheString) - 1)
  else
    Result := TheString;
end;

function MakeFileName(TheRoot, TheFile: string): string;
begin
  if copy(TheRoot, Length(TheRoot), 1) <> '\' then
    Result := TheRoot + '\' + TheFile
  else
    Result := TheRoot + TheFile;
end;

function GetDLLFullPath: string;
var
  Buffer: array[0..MAX_PATH - 1] of Char;
  Len: DWORD;
begin
  try
    Len := Winapi.Windows.GetModuleFileName(HInstance, Buffer, Length(Buffer));
    if Len = 0 then
      RaiseLastOSError;
    SetString(Result, Buffer, Len);
  except
    Result := EmptyStr;
  end;
end;

function GetDLLVersion(const FileName: string): string;
var
  InfoSize, Handle: DWORD;
  Buffer: TBytes;
  FixedPtr: PVSFixedFileInfo;
  ValueSize: DWORD;
begin
  try
    InfoSize := Winapi.Windows.GetFileVersionInfoSize(PChar(FileName), Handle);
    if InfoSize = 0 then
      RaiseLastOSError;

    SetLength(Buffer, InfoSize);

    if not Winapi.Windows.GetFileVersionInfo(PChar(FileName), Handle, InfoSize, Buffer) then
      RaiseLastOSError;

    if not Winapi.Windows.VerQueryValue(Buffer, '\', Pointer(FixedPtr), ValueSize) then
      RaiseLastOSError;

    Result := Format('%d.%d.%d.%d', [
        LongRec(FixedPtr.dwFileVersionMS).Hi,
        LongRec(FixedPtr.dwFileVersionMS).Lo,
        LongRec(FixedPtr.dwFileVersionLS).Hi,
        LongRec(FixedPtr.dwFileVersionLS).Lo
        ]);
  except
    Result := EmptyStr;
  end;
end;

function GetConfigDir: string;
const
  Starter = '-profiles=';
var
  I: Integer;
  Arg, Rest, Folder: string;
begin
  try
    //  Folder := '@hive';
    Folder := '';
    for I := 1 to ParamCount do
    begin
      Arg := ParamStr(I);
      if Length(Arg) < Length(Starter) then
        Continue;
      if not SameText(Copy(Arg, 1, Length(Starter)), Starter) then
        Continue;
      Rest := Trim(Copy(Arg, Length(Starter) + 1, MaxInt));
      if Rest <> '' then
        Folder := Rest;
    end; //for I := 1 to ParamCount do

    //fallback to location of dll if -profiles not specified (mainly when testing dll)
    if trim(folder) = emptystr then
      folder := DLLPath;

    // resolve against the current directory, like Poco::Path::resolve
    Result := ExpandFileName(IncludeTrailingPathDelimiter(Folder));
    Result := IncludeTrailingPathDelimiter(Result);
  except
    Result := EmptyStr;
  end;
end;

procedure LogIt(TheMsg: string; TheFile: string = '');
var
  fs: TFileStream;
  Buf: TBytes;
  FLogFile, TheMessage: string;
  TheDir: string;
begin
  // Gone once finalization has run. Anything still logging after that is on its
  // way out, so drop the line rather than fault.
  if not Assigned(LogCriticalSection) then
    Exit;
  try
    LogCriticalSection.Enter;
    try
      fs := nil;
      try
        if trim(TheFile) = '' then
          FLogFile := MakeFileName(AppDir, 'log_' + FormatDateTime('yyyy_mm_dd', now) + '.log')
        else
        begin
          //a bare file name goes beside the profile, not nowhere
          if ExtractFilePath(TheFile) = '' then
            TheFile := MakeFileName(AppDir, TheFile);
          TheDir := ExtractFilePath(TheFile);
          if trim(TheDir) <> '' then
            if not DirectoryExists(TheDir) then
              ForceDirectories(TheDir);
          if not DirectoryExists(TheDir) then
            Exit;
          FLogFile := TheFile;
        end;
        { Create only when it is not there. Falling back to fmCreate on any open failure truncated the whole
          log whenever something else held it (an editor, a scanner) - losing a line beats losing the file. }
        if FileExists(FLogFile) then
          fs := TFileStream.Create(FLogFile, fmOpenWrite or fmShareDenyNone)
        else
          fs := TFileStream.Create(FLogFile, fmCreate or fmShareDenyNone);
        fs.Seek(0, soFromEnd);
        TheMessage := FormatDateTime('yyyy-mm-dd hh:nn:ssAM/PM', Now) + ' - ' + CleanString(TheMsg) + sLineBreak;
        // UTF8, not TEncoding.Default. Default is the machine's ANSI codepage,
        // so the same player name or classname produced different bytes on
        // different servers and anything non-ASCII came out mangled. GetBytes
        // emits no BOM, so appending stays clean.
        Buf := TEncoding.UTF8.GetBytes(TheMessage);
        fs.Write(Buf[0], Length(Buf));
      finally
        fs.Free;
      end;
    finally
      LogCriticalSection.Leave;
    end;
  except
    // Swallow any exceptions from logging to avoid raising in exception contexts
  end;
end;

const
  LevelNames: array[THiveLogLevel] of string = (
    'None', 'Fatal', 'Critical', 'Error', 'Warning',
    'Notice', 'Information', 'Debug', 'Trace');

function ParseHiveLogLevel(const S: string; Default: THiveLogLevel): THiveLogLevel;
var
  L: THiveLogLevel;
  T: string;
begin
  T := LowerCase(Trim(S));
  if T = '' then
    Exit(Default);
  for L := Low(THiveLogLevel) to High(THiveLogLevel) do
    if T = LowerCase(LevelNames[L]) then
      Exit(L);
  Result := Default;
end;

function HiveLogLevelName(Level: THiveLogLevel): string;
begin
  Result := LevelNames[Level];
end;

procedure RefreshLogLevel;
var
  Ini: TMemIniFile;
  NewLevel: THiveLogLevel;
begin
  if HiveIniPath = '' then
    Exit;
  try
    Ini := TMemIniFile.Create(HiveIniPath);
    try
      //no default: a missing key or file, or a half-saved one, keeps the current level
      NewLevel := ParseHiveLogLevel(Ini.ReadString('Logger', 'Level', ''), HiveLogLevel);
    finally
      FreeAndNil(Ini);
    end;
    if NewLevel <> HiveLogLevel then
    begin
      //straight to LogIt so the switch is recorded whatever either level filters
      LogIt('HiveExt: [Notice] Logging level changed from ' + LevelNames[HiveLogLevel] + ' to ' + LevelNames[NewLevel],
        HiveLogName);
      HiveLogLevel := NewLevel;
    end; //if NewLevel <> HiveLogLevel then
  except
    // unreadable right now (mid-save, locked) - keep the current level, the next request reads it again
  end;
end;

function LogAccepts(Level: THiveLogLevel): Boolean;
begin
  Result := (HiveLogLevel <> hlNone) and (Ord(Level) <= Ord(HiveLogLevel));
end;

procedure HiveLog(Level: THiveLogLevel; const Source, Msg: string);
begin
  if not LogAccepts(Level) then
    Exit;
  // LogIt timestamps every line, so no need to prepend one like hive did
  LogIt(Source + ': [' + LevelNames[Level] + '] ' + Msg, HiveLogName);
end;

//the legacy CHILD:302 stream calls once per object - not worth rereading the ini for each
function IsStreamCall(const Request: AnsiString): Boolean;
var
  I: Integer;
begin
  I := 1;
  while (I <= Length(Request)) and CharInSet(Request[I], [' ', #9, #10, #13]) do
    Inc(I);
  Result := Copy(Request, I, 10) = AnsiString('CHILD:302:');
end;

function HiveCallExtension(const Request: AnsiString; OutputSize: Integer): AnsiString;
begin
  Result := '';
  try
    if DataModuleHive = nil then
    begin
      DataModuleHive := TDataModuleHive.Create(nil);
      if not DataModuleHive.Startup then
      begin
        // HiveExt exits the process here; inside dzfunctions that would take
        // the whole Arma server down, so drop the instance and let the next
        // call retry. Arma sees an empty reply either way.
        FreeAndNil(DataModuleHive);
        Exit;
      end;
    end;

    if not IsStreamCall(Request) then
      RefreshLogLevel;
    Result := DataModuleHive.CallExtension(Request, OutputSize);

    if DataModuleHive.ShutdownRequested then
      FreeAndNil(DataModuleHive); // the destructor does the teardown
  except
    on E: Exception do
    begin
      //still nothing back to Arma - that is how HiveExt reports failure - but say why
      HiveLog(hlError, 'HiveExt', 'Unhandled ' + E.ClassName + ': ' + E.Message + ' for ' + string(Request));
      Result := '';
    end; //on E: Exception do
  end;
end;

function IsHiveRequest(const Request: AnsiString): Boolean;
var
  I: Integer;
begin
  I := 1;
  while (I <= Length(Request)) and CharInSet(Request[I], [' ', #9, #10, #13]) do
    Inc(I);
  Result := Copy(Request, I, 6) = AnsiString('CHILD:');
end;

function ReadIniBool(AValue: string; Default: Boolean): Boolean;
begin
  // case-insensitive on purpose: Poco's getBool was, so stock HiveExt honours
  // "True"/"TRUE" in an ini. Comparing raw meant anything but all-lowercase
  // silently fell through to the default.
  AValue := LowerCase(Trim(AValue));

  if AValue = '' then
    Exit(Default);
  if (AValue = 'true') or (AValue = 'yes') or (AValue = 'on') or (AValue = '1') then
    Result := True
  else if (AValue = 'false') or (AValue = 'no') or (AValue = 'off') or (AValue = '0') then
    Result := False
  else
    Result := Default;
end;

procedure RVExtension(toArma: PAnsiChar; outputSize: Integer; fromArma: PAnsiChar); stdcall; export;
var
  FunctionName: string;
  LineString, ParamString: AnsiString;
  Params: TStringList;
  tmpFromArma: string;
  HiveReply: AnsiString;
begin
  // DLLPath first: GetConfigDir falls back to it when -profiles= is absent, and
  // an empty fallback resolves to the drive root instead of the DLL folder.
  if DLLFullPath = EmptyStr then
    DLLFullPath := GetDLLFullPath;

  if DLLPath = EmptyStr then
    DLLPath := ExtractFilePath(DLLFullPath);

  if DLLName = EmptyStr then
    DLLName := TPath.GetFileNameWithoutExtension(DLLFullPath);

  if DLLVersion = EmptyStr then
    DLLVersion := GetDLLVersion(DLLFullPath);

  if AppDir = EmptyStr then
    AppDir := GetConfigDir;

  //toArma is Arma's output buffer - nothing has been written yet, and it may not be terminated
  if DebugLog then
    LogIt('procedure RVExtension(outputSize: Integer = ' + IntToStr(outputSize) +
      '; fromArma: PAnsiChar = ' + string(fromArma) + '); stdcall; export;');

  // HiveExt replacement. This is the only place the two sides meet: a CHILD
  // payload goes to the hive datamodule and returns here, everything else
  // carries on into dzfunctions untouched. An empty reply means write nothing
  // at all to the buffer - that is how HiveExt signals failure.
  if IsHiveRequest(AnsiString(fromArma)) then
  begin
    HiveReply := HiveCallExtension(AnsiString(fromArma), outputSize);
    if HiveReply <> '' then
      System.AnsiStrings.StrLCopy(toArma, PAnsiChar(HiveReply), outputSize - 1);
    Exit;
  end;

  tmpFromArma := string(fromArma);
  if pos('CHILD', tmpFromArma) > 0 then
  begin
    FunctionName := copy(string(tmpFromArma), 1, pos(':', string(fromArma)) - 1);
    LineString := AnsiString(copy(string(tmpFromArma), length(FunctionName) + 2, length(string(fromArma))));
    FunctionName := FunctionName + ':' + copy(string(LineString), 1, pos(':', string(LineString)) - 1);
    LineString := AnsiString(copy(string(tmpFromArma), length(FunctionName) + 2, length(string(tmpFromArma))));
  end // if pos('CHILD', fromArma) > 0 then
  else
  begin
    if pos(':', string(fromArma)) > 0 then
      FunctionName := copy(string(fromArma), 1, pos(':', string(fromArma)) - 1)
    else
      FunctionName := string(fromArma);
    LineString := AnsiString(copy(string(fromArma), length(FunctionName) + 2, length(string(fromArma))));
  end;
  Params := TStringList.Create;
  try
    try
      Params.Clear;
      repeat
        if pos(AnsiString(':'), LineString) > 0 then
          ParamString := copy(LineString, 1, pos(AnsiString(':'), LineString) - 1)
        else
        begin
          ParamString := LineString;
          LineString := AnsiString(EmptyStr);
        end;
        LineString := AnsiString(copy(LineString, pos(AnsiString(':'), LineString) + 1, length(LineString)));
        Params.Add(string(ParamString));
        ParamString := AnsiString(EmptyStr);
      until (LineString = AnsiString(EmptyStr)) and (pos(AnsiString(':'), LineString) = 0);
      LineString := ExecuteFunction(FunctionName, Params);
    except
      on E: exception do
        if LineString = AnsiString(EmptyStr) then
          LineString := '["ERROR","' + AnsiString(E.Message) + '"]'
        else
          LineString := LineString + ',"' + AnsiString(E.Message) + '"]';
    end;
  finally
    // Copy here, not in the try. Previously the copy sat before the raise
    // point, so any exception left toArma untouched and Arma read whatever
    // happened to be in the buffer - a failure looked like garbage instead of
    // naming itself.
    if LineString <> AnsiString(EmptyStr) then
      System.AnsiStrings.StrLCopy(toArma, PAnsiChar(LineString), outputSize - 1);
    FreeAndNil(Params);
  end;
end;

initialization
  { Owned here, by the unit that declares it. Created before any code can run,
    so there is no lazy-create race and no ordering assumption about who logs
    first. Previously it was created on the first RVExtension call and freed by
    two different datamodules - dmcustom.DeInitializeDLL freed it on a plain
    "deinitialize:" while the hive worker thread was still logging through it. }
  LogCriticalSection := TCriticalSection.Create;

finalization
  FreeAndNil(LogCriticalSection);

end.

