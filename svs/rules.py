"""Keyword rules: which garment a product is and which search terms it carries.

The rules live in the database (ref.term_rule, ref.garment_rule), not in code,
so changing a rule is a data change that the next run picks up.
"""
import re
import unicodedata


def normalize(text: str | None) -> str:
    """Lowercase and strip accents: 'Calça Crochê' -> 'calca croche'."""
    t = unicodedata.normalize("NFKD", (text or "").lower())
    return "".join(c for c in t if not unicodedata.combining(c))


def composition(description: str | None) -> str:
    """The fabric part of a description ('composição: 100% linho' / 'tecido linho')."""
    d = normalize(description)
    m = re.search(r"composi\w*\s*:?\s*([^.]{0,80})", d) or re.search(r"tecido\s*([a-z ]{0,40})", d)
    return m.group(1) if m else ""


def search_text(name, color, category, description) -> str:
    """What a rule looks at: name, colour, category and fabric. Not the full description,
    which is full of styling tips ('pairs well with a linen shirt') that would create false hits."""
    return " ".join([normalize(name), normalize(color), normalize(category), composition(description)])


class Matcher:
    def __init__(self, term_rules: list[tuple[str, int, str]], garment_rules: list[tuple[int, str, str]]):
        self.terms: dict[str, list[re.Pattern]] = {}
        for term, _, pattern in sorted(term_rules, key=lambda r: (r[0], r[1])):
            self.terms.setdefault(term, []).append(re.compile(pattern))
        self.garments = [(g, re.compile(p)) for _, g, p in sorted(garment_rules)]

    def garment(self, name: str | None) -> str:
        n = normalize(name)
        return next((g for g, rx in self.garments if rx.search(n)), "Other")

    def terms_for(self, text: str) -> list[str]:
        return [t for t, conds in self.terms.items() if all(rx.search(text) for rx in conds)]
