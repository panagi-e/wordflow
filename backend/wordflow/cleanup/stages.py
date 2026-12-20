"""The cleanup stages, each behind one interface (transcript in, transcript
out) with a stable key used for its Settings toggle. The pinned order is
punctuation, filler, dictionary, British, em dash (AC-3.5-a). The dictionary
stage marks its output protected so the British stage cannot rewrite it
(AC-3.5-b)."""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Protocol

from wordflow.cleanup.doc import CleanupDoc, Segment
from wordflow.dictionary.apply import DictEntry, apply_dictionary
from wordflow.language.british import convert_to_british
from wordflow.language.emdash import strip_em_dashes
from wordflow.language.flag import flag_unknown_words


@dataclass
class CleanupContext:
    fillers: list[str] = field(default_factory=list)
    dict_entries: list[DictEntry] = field(default_factory=list)


class CleanupStage(Protocol):
    key: str

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc: ...


class PunctuationStage:
    """Light normalisation of the model's already-punctuated output: collapse
    whitespace, trim, and capitalise the first letter. Never rewrites words."""

    key = "punctuation"

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc:
        def normalise(text: str) -> str:
            text = re.sub(r"\s+", " ", text).strip()
            if text and text[0].isalpha() and text[0].islower():
                text = text[0].upper() + text[1:]
            return text

        return doc.map_plain(normalise)


# Single-word fillers that are also ordinary English words. Like every
# multi-word filler ("you know", "I mean"), these are stripped only when they
# stand alone as an interjection, never mid-clause, so "Do you know where the
# file is?", "I like it", "so that" and "well done" survive untouched.
AMBIGUOUS_FILLERS = frozenset({
    "like", "so", "well", "right", "okay", "ok", "now", "see", "look", "listen",
    "just", "anyway", "yeah", "mean", "know", "actually", "literally",
})

_SENTENCE_END = ".!?"
_CLAUSE_PUNCT = ",;:" + _SENTENCE_END


def is_ambiguous_filler(filler: str) -> bool:
    """True when a filler can also be meaningful words, so it is stripped only
    when it is delimited as an interjection (see FillerStage)."""
    return len(filler.split()) > 1 or filler.strip().lower() in AMBIGUOUS_FILLERS


class FillerStage:
    """Strip the conservative, editable filler list, keeping sentence structure
    and meaning intact (AC-3.1).

    Pure hesitation sounds (um, uh, er, erm, hmm, ...) and any other
    unambiguous single word in the list are removed wherever they occur.
    Ambiguous fillers (every multi-word phrase such as "you know" or "I mean",
    and real words such as "like", "so", "well") are removed only as an
    interjection: at the start of the text or a clause and followed by a comma
    ("You know, it works"), or after a comma and followed by a comma, clause
    punctuation or the end of the text ("it is, you know, quite fast"; "it's
    fine, I mean."). Anything else ("Do you know where the file is?", "Let me
    know if you know the answer", "I like it", "so that", "well done") is left
    alone. The rule is deterministic and errs towards keeping words."""

    key = "filler"

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc:
        fillers = [f.strip() for f in ctx.fillers if f.strip()]
        if not fillers:
            return doc
        ambiguous = {" ".join(f.lower().split()) for f in fillers if is_ambiguous_filler(f)}
        # Longest first so multi-word fillers win over their first word.
        alternation = "|".join(
            r"\s+".join(re.escape(w) for w in f.split())
            for f in sorted(fillers, key=len, reverse=True)
        )
        pattern = re.compile(rf"(?<!\w)(?:{alternation})(?!\w)", re.IGNORECASE)

        def strip_matches(text: str) -> str:
            out: list[str] = []
            pos = 0
            # Set when a filler opened a sentence; stays set until a letter has
            # actually been capitalised, so a run of leading fillers ("Um, um,
            # yes") still capitalises the first real word.
            capitalise_next = False
            for m in pattern.finditer(text):
                if m.start() < pos:
                    continue
                left = text[:m.start()].rstrip()
                lch = left[-1] if left else ""
                right = text[m.end():]
                right_stripped = right.lstrip()
                rch = right_stripped[:1]
                at_clause_start = lch == "" or lch in _CLAUSE_PUNCT
                phrase = " ".join(m.group(0).lower().split())
                if phrase in ambiguous:
                    delimited = (at_clause_start and rch == ",") or (
                        lch == "," and (rch == "" or rch in _CLAUSE_PUNCT))
                    if not delimited:
                        continue
                chunk = text[pos:m.start()]
                if capitalise_next:
                    chunk, done = _capitalise_first(chunk)
                    capitalise_next = not done
                out.append(chunk)
                pos = m.end()
                # Nothing but fillers so far in this sentence?
                sentence_empty = not _has_content(_current_sentence("".join(out)))
                if rch == "," or (rch and rch in _SENTENCE_END and sentence_empty):
                    # The filler's own comma, or the full stop of a sentence that
                    # was nothing but fillers ("Hmm. Let me think", "Hmm, you know.").
                    pos += (len(right) - len(right_stripped)) + 1
                if sentence_empty:
                    capitalise_next = True
            tail = text[pos:]
            if capitalise_next:
                tail, _ = _capitalise_first(tail)
            out.append(tail)
            return "".join(out)

        def strip(text: str) -> str:
            stripped = strip_matches(text)
            if stripped == text:
                return text  # no filler removed: leave the text exactly as it was
            text = stripped
            text = re.sub(r"\s+([,.;:!?])", r"\1", text)         # no space before punctuation
            text = re.sub(r"([,;:])(\s*[,;:])+", r"\1", text)    # collapse punctuation runs
            text = re.sub(r"[,;:]+(?=[.!?])", "", text)          # no comma before a full stop
            text = re.sub(r"(^|[.!?]\s*)[,;:]+\s*", r"\1", text)  # drop orphan punctuation at a start
            text = re.sub(r"\s{2,}", " ", text)
            text = re.sub(r"^[\s,;:]+", "", text)
            # A dangling comma left by a removed trailing filler; a colon or
            # semicolon the speaker dictated ("The options are:") is kept.
            text = re.sub(r"[\s,]+$", "", text)
            return text.strip()

        return doc.map_plain(strip)


def _capitalise_first(text: str) -> tuple[str, bool]:
    """Upper-case the first letter of text (skipping spaces and commas), used
    when a filler that began a sentence has been removed. Returns the text and
    whether the start of a word was reached (capitalised, or found to begin with
    something other than a letter); False means text held only spaces and
    punctuation, so the next chunk must be capitalised instead."""
    for i, ch in enumerate(text):
        if ch.isalpha():
            return text[:i] + ch.upper() + text[i + 1:], True
        if not (ch.isspace() or ch in ",;:" + _SENTENCE_END):
            return text, True
    return text, False


def _current_sentence(text: str) -> str:
    """The part of text after its last sentence-ending punctuation."""
    idx = max(text.rfind(ch) for ch in _SENTENCE_END)
    return text[idx + 1:]


def _has_content(text: str) -> bool:
    return any(ch.isalnum() for ch in text)


class DictionaryStage:
    """Apply the personal dictionary, marking each replacement protected so no
    later stage rewrites it (AC-3.5-b)."""

    key = "dictionary"

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc:
        if not ctx.dict_entries:
            return doc
        out: list[Segment] = []
        for seg in doc.segments:
            if seg.protected:
                out.append(seg)
            else:
                out.extend(apply_dictionary(seg.text, ctx.dict_entries))
        return CleanupDoc(out, list(doc.flags))


class BritishStage:
    """The American-to-British conversion over plain segments only, plus the
    read-only Hunspell flag. Protected dictionary output is skipped."""

    key = "british"

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc:
        converted = doc.map_plain(convert_to_british)
        allow = {e.canonical for e in ctx.dict_entries}
        plain_text = "".join(s.text for s in converted.segments if not s.protected)
        flags = flag_unknown_words(plain_text, allowlist=allow)
        return CleanupDoc(converted.segments, flags)


class EmDashStage:
    """Strip em dashes last, matching Polenta's convention (AC-3.3)."""

    key = "emdash"

    def apply(self, doc: CleanupDoc, ctx: CleanupContext) -> CleanupDoc:
        return doc.map_plain(strip_em_dashes)


def default_stages() -> list[CleanupStage]:
    """The five stages in the pinned PRD order."""
    return [PunctuationStage(), FillerStage(), DictionaryStage(), BritishStage(), EmDashStage()]
