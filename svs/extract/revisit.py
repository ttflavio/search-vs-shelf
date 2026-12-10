"""Revisit the products of an earlier collection (a fixed panel), so prices and availability
can be compared over time. A fresh random sample would share almost no products with the last one.

Reads each product page's JSON-LD (schema.org/Product), same rules as catalogs.py: public pages only,
robots.txt respected, one request every ~2 s.

Products that are gone (404 or no Product data) are left out of the output CSV: for the pipeline,
a product missing from a snapshot is off the shelf. Out-of-stock products are still listed, so they
stay, with em_estoque = 0. Every product's outcome is
written to <output>.status.csv, so a network error is never mistaken for a product leaving the shelf.

Uso: python -m svs.extract.revisit data/raw/2026-12-08/renner.csv data/raw/2026-12-10/renner.csv
"""
import csv
import json
import re
import sys
import urllib.error
from datetime import date

import time

from .catalogs import CAMPOS, _get, limpa


def get(url):
    """Like catalogs.get, but a 404/410 is an answer (the product is gone), not something to retry."""
    for t in range(3):
        try:
            return _get(url)
        except urllib.error.HTTPError as e:
            if e.code in (404, 410) or t == 2:
                raise
        except Exception:
            if t == 2:
                raise
        time.sleep(15 * (t + 1))


def product_ld(page: str) -> dict | None:
    for m in re.finditer(r'<script[^>]*ld\+json[^>]*>(.*?)</script>', page, re.S):
        try:
            d = json.loads(m.group(1))
        except Exception:
            continue
        for item in (d if isinstance(d, list) else [d]):
            if isinstance(item, dict) and item.get("@type") == "Product":
                return item
    return None


def offer_info(prod: dict) -> tuple[str, bool]:
    """(price, in_stock) from offers, which may be one Offer, a list, or an AggregateOffer."""
    of = prod.get("offers") or {}
    if isinstance(of, list):
        of = of[0] if of else {}
    inner = of.get("offers") if isinstance(of.get("offers"), list) else [of]
    price = of.get("lowPrice") or of.get("price") or next((o.get("price") for o in inner if o.get("price")), "")
    avail = [str(o.get("availability", "")) for o in inner if o.get("availability")]
    in_stock = not avail or any("InStock" in a for a in avail)
    return str(price) if price not in (None, "") else "", in_stock


FIELDS = CAMPOS + ["em_estoque"]


def main():
    """python -m svs.extract.revisit <previous.csv> <output.csv> [--retry-status out_of_stock]
    With --retry-status, only the products that had that status in <output>.status.csv are fetched
    again and appended (used once, when the first version of this script skipped out-of-stock rows)."""
    previous, output = sys.argv[1], sys.argv[2]
    retry = sys.argv[4] if len(sys.argv) > 4 and sys.argv[3] == "--retry-status" else None
    status_path = output.replace(".csv", ".status.csv")
    today = date.today().isoformat()
    rows = list(csv.DictReader(open(previous, encoding="utf-8")))
    if retry:
        ids = {r["id"] for r in csv.DictReader(open(status_path, encoding="utf-8")) if r["status"] == retry}
        rows = [r for r in rows if r["id"] in ids]
    mode = "a" if retry else "w"
    counts = {"ok": 0, "gone": 0, "out_of_stock": 0, "error": 0}
    with open(output, mode, newline="", encoding="utf-8") as f, \
         open(status_path.replace(".status.csv", ".retry.csv") if retry else status_path, "w", newline="", encoding="utf-8") as fs:
        w = csv.DictWriter(f, fieldnames=FIELDS)
        ws = csv.writer(fs)
        if not retry:
            w.writeheader()
        ws.writerow(["id", "status", "detail"])
        for i, old in enumerate(rows, 1):
            try:
                page = get(old["url"])
            except urllib.error.HTTPError as e:
                status, detail = ("gone", f"http {e.code}") if e.code in (404, 410) else ("error", f"http {e.code}")
            except Exception as e:
                status, detail = "error", type(e).__name__
            else:
                prod = product_ld(page)
                if not prod:
                    status, detail = "gone", "no product data"
                else:
                    price, in_stock = offer_info(prod)
                    status, detail = ("ok" if in_stock else "out_of_stock"), ""
                    # still listed on the site: on the shelf, with its stock flag
                    new = dict(old)
                    new.update({"nome": (prod.get("name") or old["nome"]).strip(),
                                "preco": price or old["preco"],
                                "descricao": limpa(prod.get("description")) or old["descricao"],
                                "coletado_em": today, "em_estoque": "1" if in_stock else "0"})
                    w.writerow({k: new.get(k, "") for k in FIELDS})
                    f.flush()
            counts[status] += 1
            ws.writerow([old["id"], status, detail])
            fs.flush()
            if i % 25 == 0:
                print(f"{i}/{len(rows)} {counts}", flush=True)
    print("done", counts, flush=True)


if __name__ == "__main__":
    main()
