import csv
import pathlib

import pytest

from svs.rules import Matcher, composition, normalize, search_text

SEEDS = pathlib.Path(__file__).resolve().parent.parent / "data" / "seeds"


@pytest.fixture(scope="module")
def matcher():
    def read(name):
        with open(SEEDS / name, encoding="utf-8", newline="") as f:
            return list(csv.DictReader(f))
    terms = [(r["term"], int(r["condition_no"]), r["pattern"]) for r in read("term_rules.csv")]
    garments = [(int(r["priority"]), r["garment"], r["pattern"]) for r in read("garment_rules.csv")]
    return Matcher(terms, garments)


def test_normalize_strips_accents_and_case():
    assert normalize("Calça de CROCHÊ") == "calca de croche"
    assert normalize(None) == ""


def test_composition_reads_fabric_only():
    assert "linho" in composition("Vestido leve. Composição: 55% linho, 45% viscose. Combina com sandália.")
    # styling tips after the fabric are ignored
    assert "sandalia" not in composition("Composição: 100% linho. Combina com sandália.")


@pytest.mark.parametrize("name, expected", [
    ("Calça Pantalona em Linho Bege", {"calça pantalona", "calça de linho"}),
    ("Women's Barrel Leg Denim Jeans", {"barrel jeans"}),
    ("Saia Midi Acetinada Preta", {"saia de cetim"}),
    ("Vestido Midi de Renda Off White", {"vestido de renda"}),
    ("Blusa Oncinha Manga Longa", {"animal print"}),
])
def test_terms(matcher, name, expected):
    assert set(matcher.terms_for(search_text(name, "", "", ""))) == expected


def test_all_conditions_must_match(matcher):
    # linen without a dress is not "vestido de linho"
    assert "vestido de linho" not in matcher.terms_for(search_text("Camisa de Linho", "", "", ""))


def test_word_boundaries_avoid_false_hits(matcher):
    # "credit" contains "red" but is not red; "shorts" in a dress name is not tailoring
    assert "vermelho cereja" not in matcher.terms_for("credit card dress")


@pytest.mark.parametrize("name, garment", [
    ("Vestido Longo Franzido", "Dress"),
    ("Macacão Pantalona", "Jumpsuit"),          # priority: jumpsuit before trousers
    ("Calça Jeans Reta", "Trousers"),
    ("Cardigan de Tricô", "Knitwear"),
    ("Women's Ruffle Blouse", "Top & blouse"),
    ("Meia-calça fio 40", "Trousers"),          # documented limitation: 'calca' inside 'meia-calca'
    ("Lenço estampado", "Other"),
])
def test_garment_priority(matcher, name, garment):
    assert matcher.garment(name) == garment
