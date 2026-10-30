# Phase 3C v3 candidate: bookmark API correction

Status: syntax and synthetic verification only; **not executed against live
events**. V2 and the original sampling plan remain unchanged.

## Root cause

V2 assumes the bookmark object exposes a public `BookmarkXml` property:

```powershell
$bookmarkXml=$event.Bookmark.BookmarkXml
```

Windows PowerShell 5.1 uses .NET Framework's `EventBookmark`. That implementation
has no public property of that name. Without strict mode, PowerShell returns null
for the missing property. The validator then reports `bookmark_format` because
the supplied string is empty. This is an API mismatch before XML parsing, not
evidence of malformed Windows bookmark data.

The previous synthetic double incorrectly supplied a public `BookmarkXml`
property. That masked this defect. V3's tests use a fabricated subclass of the
actual installed `EventBookmark`, initialized through its protected serialization
constructor with fabricated bookmark text. No event reader is needed to construct
these objects. An explicit test confirms that neither the installed Framework
class nor the fabricated instance exposes the assumed public property.

This reproduces the exact v2 rule with valid fabricated metadata. No discarded
live bookmark was recovered or inspected. The API mismatch explains the observed
failure without requiring additional Security reads.

## Correct representation and smallest correction

Microsoft's [bookmark format specification](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-even6/726c3b3b-eaa6-48f2-a592-519459a4eeb1)
defines `BookmarkList` containing `Bookmark` elements with `Channel` and `RecordId`
attributes. V2's XPath `/BookmarkList/Bookmark` is correct for that XML. Requiring
one bookmark is appropriate for these separate single-channel queries.

Microsoft's [Win32 bookmark documentation](https://learn.microsoft.com/en-us/windows/win32/wes/bookmarking-events)
distinguishes rendering a bookmark with `EvtRenderBookmark` from rendering a full
event. The [.NET Framework source](https://github.com/microsoft/referencesource/blob/main/System.Core/System/Diagnostics/Eventing/Reader/EventBookmark.cs)
implements the documented
[`ISerializable.GetObjectData` interface](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.eventing.reader.eventbookmark.system-runtime-serialization-iserializable-getobjectdata?view=netframework-4.8.1)
and places the bookmark string in `SerializationInfo` under `BookmarkText`.
The newer [.NET public BookmarkXml property](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.eventing.reader.eventbookmark.bookmarkxml)
must not be assumed available in Windows PowerShell's Framework runtime.

V3 adds one small extraction function and replaces the one failing call site.
It invokes the public serialization interface through its public method metadata,
then obtains `BookmarkText` from the in-memory `SerializationInfo`. It does not
read private members, use a binary serializer, deserialize a binary stream,
persist a bookmark, call `ToXml()`, or request additional event fields.

The XML validator is unchanged, including size/DTD restrictions, exact channel,
record-ID consistency and fixed failed-rule reporting. Missing or failing
serialization stops at `bookmark_read` with a sanitized error. Empty or malformed
bookmark text still fails `bookmark_format`; there is no permissive fallback.

All query filters, five-per-ID / 15-total bounds, non-elevated token checks,
disposal, no-network behavior, UTC correction and definitions-only default are
unchanged. Collection still requires separate authorization and `-Mode Collect`.
This candidate targets the verified Windows PowerShell/.NET Framework API.

## Evidence

Candidate: `scripts/phase3c/phase3c-once-v3.ps1`

SHA-256:
`0c2a2d1112b10b02351c3a2d23bbd6f5ce26191cbdc8f6ed41ebb19141985093`

Regression suite: `scripts/phase3c/test-v3-synthetic.ps1`

- **122 synthetic assertions passed**, including all previous validation and
  orchestration regressions with API-shaped fabricated bookmark objects.
- V2 returns `bookmark_format`; v3 accepts the same valid fabricated bookmark
  and metadata. Null, empty, malformed and throwing bookmark cases fail closed.
- Fake readers verify five returns per ID without a sixth probe, 15 total,
  zero-match success, immediate error stops, access-denied handling, token refusal,
  handle disposal and suppression of fabricated input/exception canaries.
- Candidate syntax: zero parse errors. Test script also parsed and executed
  successfully. No native event readers or selectors were constructed.
- V2 SHA-256 remains
  `474bc450e4c1c6c36cf77e93f6e9ee99863b45b5903a8e4785d3c1b6fcde8386`.

Tests ran as inline commands in Windows PowerShell with no profile. No additional
Windows Security events were read, Windows settings or permissions changed, AWS
transmissions made, or continuous collection enabled. Stop here for approval
before any v3 live run.
