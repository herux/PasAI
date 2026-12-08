unit PasAI.Memory;

(* Memory: what lets an assistant know a member across sessions.

  The model remembers nothing between calls (example 2 showed that). Every
  form of memory is therefore text that our code stores and puts back into
  the prompt. Three kinds are used here:

  - Facts: short key/value pairs about the member ("goal" = "save 10 million
    for a laptop by June"), extracted after every turn with structured
    output and stored in a JSON file per member. They go into the system
    prompt of every future session.
  - Session notes: a few sentences summarizing past sessions, written when
    a session ends, so the next session can follow up on commitments.
  - Rolling summary: within a long session, older messages are replaced by
    a summary so the prompt stays small (CompactHistory).

  The summaries are written for one kind of assistant: what to keep (a
  coach keeps commitments, a designer keeps colours and corrections) and how
  the two sides are called in the transcript. TSummaryStyle carries that, so
  any application can reuse the rolling summary with its own instruction;
  the functions without a style use the coach of the companion example.

  Data minimization is part of the design: the extraction prompt forbids
  storing account numbers, ID numbers, passwords and health details. What
  is never stored cannot leak.

  File format (data/members/ID.json):
    {"id": "heru", "state": "coaching", "sessions": 3,
     "summary": "...", "facts": {"name": "Heru", "goal": "..."}} *)

{$IFDEF FPC}{$mode delphi}{$ENDIF}{$H+}

interface

uses
  Classes, SysUtils, PasAI.Types, PasAI.Provider;

type
  TMemberProfile = class
  private
    FId: string;
    FState: string;
    FSummary: string;
    FSessions: Integer;
    FFacts: TStringList;   // name=value, keys in snake_case
    FFileName: string;
  public
    constructor Create(const AId, AFileName: string);
    destructor Destroy; override;
    { Load ADir/AId.json, or return an empty profile if it does not exist. }
    class function Load(const ADir, AId: string): TMemberProfile;
    procedure Save;
    function HasFact(const AKey: string): Boolean;
    { The facts as "- key: value" lines, for a prompt. }
    function FactsAsText: string;
    property Id: string read FId;
    property State: string read FState write FState;
    property Summary: string read FSummary write FSummary;
    property Sessions: Integer read FSessions write FSessions;
    property Facts: TStringList read FFacts;
    property FileName: string read FFileName;
  end;

  { How conversations are summarized: the system instruction (what the notes
    keep, in which language) and the names of the two sides in the
    transcript the model reads. }
  TSummaryStyle = record
    Instruction: string;
    UserLabel: string;
    AssistantLabel: string;
  end;

{ The style of the companion example: notes for a personal finance habits
  coach, "Member" and "Coach". }
function CoachSummaryStyle: TSummaryStyle;

{ The user and non-empty assistant messages of AMessages as
  "<label>: <text>" lines (system and tool messages are left out). }
function ConversationTranscript(const AMessages: TChatMessages; const AStyle: TSummaryStyle): string;

{ Notes merging APrevious with what happened in AMessages, written as
  AStyle.Instruction asks. }
function SummarizeConversation(AProvider: TLLMProvider; const AMessages: TChatMessages;
  const APrevious: string; const AStyle: TSummaryStyle): string;

{ Extract durable facts from one exchange and merge them into AProfile.
  Adds "key=value" to AChanges for every fact that is new or changed.
  Does not save the profile. }
procedure UpdateFacts(AProvider: TLLMProvider; AProfile: TMemberProfile;
  const AMemberText, AAssistantText: string; AChanges: TStrings);

{ Short notes for the coach, merging APrevious with what happened in
  AMessages. Written in English so notes stay consistent across sessions. }
function SummarizeSession(AProvider: TLLMProvider; const AMessages: TChatMessages;
  const APrevious: string): string;

{ When AHistory holds more than AMaxMessages, summarize all but the last
  AKeep messages into ANotes and drop them. Returns True if it compacted. }
function CompactHistory(AProvider: TLLMProvider; var AHistory: TChatMessages;
  var ANotes: string; AMaxMessages, AKeep: Integer): Boolean; overload;

{ The same with the notes written in AStyle. }
function CompactHistory(AProvider: TLLMProvider; var AHistory: TChatMessages;
  var ANotes: string; AMaxMessages, AKeep: Integer; const AStyle: TSummaryStyle): Boolean; overload;

implementation

uses
  PasAI.Json, PasAI.Structured;

const
  FACTS_SCHEMA =
    '{"type": "object", "properties": {"facts": {"type": "array", "items": ' +
    '{"type": "object", "properties": {"key": {"type": "string"}, ' +
    '"value": {"type": "string"}}, "required": ["key", "value"]}}}, ' +
    '"required": ["facts"]}';

  FACTS_PROMPT =
    'You maintain the profile of a member of a personal finance habits ' +
    'coaching service. From the latest exchange, extract durable facts about ' +
    'the member that are worth remembering in future sessions: their name, ' +
    'goals (what, how much, by when), income or spending figures they share, ' +
    'preferences, and commitments they make. ' +
    'Use short snake_case keys, and reuse an existing key when a fact changes. ' +
    'Only record what the member said, never guesses. ' +
    'Never record account numbers, card numbers, ID numbers, passwords, or ' +
    'health information. ' +
    'Return {"facts": []} when there is nothing new.';

{ TMemberProfile }

constructor TMemberProfile.Create(const AId, AFileName: string);
begin
  inherited Create;
  FId := AId;
  FFileName := AFileName;
  FFacts := TStringList.Create;
end;

destructor TMemberProfile.Destroy;
begin
  FFacts.Free;
  inherited Destroy;
end;


class function TMemberProfile.Load(const ADir, AId: string): TMemberProfile;
var
  Root: TJSONObject;
  D: TJSONValue;
  I: Integer;
begin
  Result := TMemberProfile.Create(AId, IncludeTrailingPathDelimiter(ADir) + AId + '.json');
  if not FileExists(Result.FileName) then
    Exit;

  try
    Root := ParseJsonObject(LoadTextFileUtf8(Result.FileName));
    try
      Result.FState := JsonStringOr(Root, 'state', '');
      Result.FSummary := JsonStringOr(Root, 'summary', '');
      D := JsonFind(Root, 'sessions');
      if (D <> nil) and (JsonKind(D) = jkNumber) then
        Result.FSessions := JsonAsInteger(D);
      D := JsonFind(Root, 'facts');
      if (D <> nil) and (JsonKind(D) = jkObject) then
        for I := 0 to JsonCount(D) - 1 do
          Result.FFacts.Values[JsonName(TJSONObject(D), I)] := JsonAsString(JsonItem(D, I));
    finally
      Root.Free;
    end;
  except
    on E: Exception do
    begin
      Result.Free;
      raise EPasAIError.CreateFmt('Cannot read profile %s: %s',
        [IncludeTrailingPathDelimiter(ADir) + AId + '.json', E.Message]);
    end;
  end;
end;

procedure TMemberProfile.Save;
var
  O, Facts: TJSONObject;
  Text: string;
  I: Integer;
begin
  O := JsonNewObject;
  try
    JsonAddString(O, 'id', FId);
    JsonAddString(O, 'state', FState);
    JsonAddInteger(O, 'sessions', FSessions);
    JsonAddString(O, 'summary', FSummary);
    Facts := JsonNewObject;
    JsonAddValue(O, 'facts', Facts);
    for I := 0 to FFacts.Count - 1 do
      JsonAddString(Facts, FFacts.Names[I], FFacts.ValueFromIndex[I]);
    Text := JsonFormat(O) + LineEnding;
  finally
    O.Free;
  end;
  SaveTextFileUtf8(FFileName, Text);
end;

function TMemberProfile.HasFact(const AKey: string): Boolean;
begin
  Result := FFacts.IndexOfName(AKey) >= 0;
end;

function TMemberProfile.FactsAsText: string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to FFacts.Count - 1 do
    Result := Result + '- ' + FFacts.Names[I] + ': ' + FFacts.ValueFromIndex[I] + LineEnding;
end;

{ Facts }

function NormalizeKey(const AKey: string): string;
var
  I: Integer;
begin
  Result := LowerCase(Trim(AKey));
  for I := 1 to Length(Result) do
    if not IsAsciiAlnum(Result[I]) then
      Result[I] := '_';
end;

procedure UpdateFacts(AProvider: TLLMProvider; AProfile: TMemberProfile;
  const AMemberText, AAssistantText: string; AChanges: TStrings);
var
  Msgs: TChatMessages;
  Obj: TJSONObject;
  List, Item: TJSONValue;
  Known, Key, Value: string;
  I: Integer;
begin
  Known := AProfile.FactsAsText;
  if Known = '' then
    Known := '(none yet)' + LineEnding;

  Msgs := nil;
  AddMessage(Msgs, ROLE_SYSTEM, FACTS_PROMPT + LineEnding + LineEnding +
    'Facts already known:' + LineEnding + Known);
  AddMessage(Msgs, ROLE_USER,
    'Member said: ' + AMemberText + LineEnding + LineEnding +
    'Coach replied: ' + AAssistantText);

  Obj := ChatStructured(AProvider, Msgs, FACTS_SCHEMA, 2);
  try
    List := JsonFind(Obj, 'facts');
    if (List = nil) or (JsonKind(List) <> jkArray) then
      Exit;
    for I := 0 to JsonCount(List) - 1 do
    begin
      Item := JsonItem(List, I);
      if JsonKind(Item) <> jkObject then
        Continue;
      Key := NormalizeKey(JsonStringOr(TJSONObject(Item), 'key', ''));
      Value := Trim(JsonStringOr(TJSONObject(Item), 'value', ''));
      if (Key = '') or (Value = '') then
        Continue;
      if AProfile.Facts.Values[Key] <> Value then
      begin
        AProfile.Facts.Values[Key] := Value;
        if AChanges <> nil then
          AChanges.Add(Key + '=' + Value);
      end;
    end;
  finally
    Obj.Free;
  end;
end;

{ Summaries }

function CoachSummaryStyle: TSummaryStyle;
begin
  Result.Instruction :=
    'You write notes for a personal finance habits coach. Combine the previous ' +
    'notes with the new conversation into at most 5 sentences: the member''s ' +
    'situation, progress, commitments they made, and open questions to follow up. ' +
    'Write in English. Output only the notes.';
  Result.UserLabel := 'Member';
  Result.AssistantLabel := 'Coach';
end;

function ConversationTranscript(const AMessages: TChatMessages; const AStyle: TSummaryStyle): string;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to High(AMessages) do
    if (AMessages[I].Role = ROLE_USER) or
       ((AMessages[I].Role = ROLE_ASSISTANT) and (AMessages[I].Content <> '')) then
    begin
      if AMessages[I].Role = ROLE_USER then
        Result := Result + AStyle.UserLabel + ': '
      else
        Result := Result + AStyle.AssistantLabel + ': ';
      Result := Result + AMessages[I].Content + LineEnding;
    end;
end;

function SummarizeConversation(AProvider: TLLMProvider; const AMessages: TChatMessages;
  const APrevious: string; const AStyle: TSummaryStyle): string;
var
  Msgs: TChatMessages;
  Previous: string;
begin
  Previous := Trim(APrevious);
  if Previous = '' then
    Previous := '(none)';
  Msgs := nil;
  AddMessage(Msgs, ROLE_SYSTEM, AStyle.Instruction);
  AddMessage(Msgs, ROLE_USER,
    'Previous notes:' + LineEnding + Previous + LineEnding + LineEnding +
    'New conversation:' + LineEnding + ConversationTranscript(AMessages, AStyle));
  Result := Trim(AProvider.Chat(Msgs));
end;

function SummarizeSession(AProvider: TLLMProvider; const AMessages: TChatMessages;
  const APrevious: string): string;
begin
  Result := SummarizeConversation(AProvider, AMessages, APrevious, CoachSummaryStyle);
end;

function CompactHistory(AProvider: TLLMProvider; var AHistory: TChatMessages;
  var ANotes: string; AMaxMessages, AKeep: Integer; const AStyle: TSummaryStyle): Boolean;
var
  Old: TChatMessages;
  Cut: Integer;
begin
  Result := Length(AHistory) > AMaxMessages;
  if not Result then
    Exit;
  Cut := Length(AHistory) - AKeep;
  Old := Copy(AHistory, 0, Cut);
  ANotes := SummarizeConversation(AProvider, Old, ANotes, AStyle);
  AHistory := Copy(AHistory, Cut, AKeep);
end;

function CompactHistory(AProvider: TLLMProvider; var AHistory: TChatMessages;
  var ANotes: string; AMaxMessages, AKeep: Integer): Boolean;
begin
  Result := CompactHistory(AProvider, AHistory, ANotes, AMaxMessages, AKeep, CoachSummaryStyle);
end;

end.
