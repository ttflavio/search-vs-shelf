"""Coleta de catálogo feminino (roupas) — projeto Search vs. Shelf.

Só páginas públicas permitidas pelo robots.txt de cada site, uma requisição a cada ~2 s.
Uso: python -m svs.extract.catalogs <cea|renner|hering|shein> <limite> data/raw/<marca>.csv
"""
import csv, gzip, json, random, re, sys, time, html
from datetime import date
import urllib.request

UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) research-portfolio (estudo de dados, baixa frequência)"
DELAY = 2.0
CAMPOS = ["marca", "id", "nome", "categoria", "preco", "preco_lista", "cor", "lancamento", "imagem", "url", "descricao", "coletado_em"]


def get(url, tentativas=3):
    for t in range(tentativas):
        try:
            return _get(url)
        except Exception:
            if t == tentativas - 1:
                raise
            time.sleep(15 * (t + 1))


def _get(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept-Encoding": "gzip"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = r.read()
        if r.headers.get("Content-Encoding") == "gzip" or data[:2] == b"\x1f\x8b":
            data = gzip.decompress(data)
    time.sleep(DELAY + random.random())
    return data.decode("utf-8", errors="replace")


def limpa(t, n=600):
    t = html.unescape(re.sub(r"<[^>]+>", " ", t or ""))
    return re.sub(r"\s+", " ", t).strip()[:n]


# ---------- C&A (VTEX IO): páginas de categoria /moda-feminina/roupas?page=N ----------
SUBCATS_CEA = ["vestidos", "blusas", "calcas", "saias", "shorts", "casacos", "macacoes"]


def cea(limite):
    """Mesmo número de peças por subcategoria, para a amostra não ficar só com a primeira da lista."""
    por_cat = -(-limite // len(SUBCATS_CEA))
    vistos = set()
    for sub in SUBCATS_CEA:
        n, pagina = 0, 1
        while n < por_cat:
            try:
                h = get(f"https://www.cea.com.br/moda-feminina/roupas/{sub}?page={pagina}")
            except Exception:
                break
            m = re.search(r'data-varname="__STATE__">\s*<script>(.*?)</script>', h, re.S)
            if not m:
                break
            st = json.loads(m.group(1))
            novos = 0
            for k, v in st.items():
                if not (isinstance(v, dict) and v.get("productName")) or k in vistos:
                    continue
                vistos.add(k)
                novos += 1
                n += 1
                pr = st.get(f"${k}.priceRange.sellingPrice", {})
                pl = st.get(f"${k}.priceRange.listPrice", {})
                cor, img = "", ""
                for kk, vv in st.items():
                    if not kk.startswith(k + ".items("):
                        continue
                    if not cor and kk.endswith(".variations.0") and vv.get("name") == "Cor":
                        cor = vv["values"]["json"][0]
                    if not img and isinstance(vv, dict) and vv.get("images"):
                        img = st.get(vv["images"][0].get("id", ""), {}).get("imageUrl", "")
                    if cor and img:
                        break
                cats = (v.get("categories") or {}).get("json") or [""]
                rel = v.get("releaseDate")
                yield {
                    "marca": "C&A", "id": v.get("productReference") or k, "nome": v["productName"],
                    "categoria": cats[0].strip("/"), "preco": pr.get("lowPrice"), "preco_lista": pl.get("lowPrice"),
                    "cor": cor, "lancamento": date.fromtimestamp(int(rel) / 1000).isoformat() if rel else "",
                    "imagem": img, "url": "https://www.cea.com.br" + v.get("link", ""),
                    "descricao": limpa(v.get("description")),
                }
                if n >= por_cat:
                    break
            if not novos:
                break
            pagina += 1


def og_image(h):
    m = re.search(r'<meta[^>]+property="og:image"[^>]+content="([^"]+)"', h) or \
        re.search(r'<meta[^>]+content="([^"]+)"[^>]+property="og:image"', h)
    return m.group(1) if m else ""


# ---------- Renner: sitemap de produtos -> página do produto (JSON-LD) ----------
PECAS = r"vestido|saia|blusa|camisa|calca|bermuda|short|blazer|jaqueta|casaco|cardigan|tricot|trico|regata|top|macacao|colete|cropped|body|conjunto|suéter|sueter|moletom|kimono|camiseta|t-shirt|jeans|pantalona|alfaiataria"
FORA = r"infantil|menin|bebe|masculin|provador|colonia|perfume|sutia|calcinha|cueca|meia|pijama|biquini|maio|sunga|tenis|sandalia|bota|bolsa|oculos|relogio|brinco|colar|kit|casa|toalha|lencol"


SO_FEMININO = r"vestido|saia|cropped|body|macacao|sutia"


def por_sitemap(marca, sitemaps, limite, idfn):
    """Sitemap de produtos -> página do produto (JSON-LD schema.org/Product)."""
    urls = []
    for sm_url in sitemaps:
        try:
            sm = get(sm_url)
        except Exception:
            break
        locs = re.findall(r"<loc>([^<]+)</loc>", sm)
        if not locs:
            break
        urls += [u for u in locs if re.search(PECAS, u, re.I) and not re.search(FORA, u, re.I)]
        if len(urls) > limite * 4:
            break
    random.seed(42)
    random.shuffle(urls)
    n = 0
    for u in urls:
        if n >= limite:
            return
        try:
            h = get(u)
        except Exception:
            continue
        prod = None
        for m in re.finditer(r'<script[^>]*ld\+json[^>]*>(.*?)</script>', h, re.S):
            try:
                d = json.loads(m.group(1))
            except Exception:
                continue
            if isinstance(d, dict) and d.get("@type") == "Product":
                prod = d
        if not prod:
            continue
        nome = prod.get("name", "").strip()
        desc = limpa(prod.get("description"))
        cat = prod.get("category", "") if isinstance(prod.get("category"), str) else ""
        texto = " ".join([nome, desc, cat, u])
        if re.search(r"masculin|infantil|menin", texto, re.I):
            continue
        if not re.search(r"feminin", texto, re.I) and not re.search(SO_FEMININO, nome, re.I):
            continue
        of = prod.get("offers") or {}
        if isinstance(of, list):
            of = of[0] if of else {}
        if of.get("@type") == "AggregateOffer" or "lowPrice" in of:
            preco = of.get("lowPrice") or of.get("price")
        else:
            preco = of.get("price")
        img = prod.get("image") or [""]
        img = img[0] if isinstance(img, list) else img
        if isinstance(img, dict):
            img = img.get("url", "")
        if img.startswith("//"):
            img = "https:" + img
        n += 1
        yield {
            "marca": marca, "id": idfn(u), "nome": nome, "categoria": cat, "preco": preco,
            "preco_lista": "", "cor": prod.get("color", ""), "lancamento": "", "imagem": img, "url": u,
            "descricao": desc,
        }


def renner(limite):
    sms = [f"https://www.lojasrenner.com.br/detail{i}.xml" for i in range(40)]
    return por_sitemap("Renner", sms, limite,
                       lambda u: re.search(r"A-(\d+)", u).group(1) if re.search(r"A-(\d+)", u) else u)


def hering(limite):
    sms = [f"https://www.hering.com.br/sitemap/product-{i}.xml" for i in range(40)]
    return por_sitemap("Hering", sms, limite, lambda u: u.rstrip("/p").rsplit("-", 1)[-1])


def shein(limite):
    """Páginas de produto da Shein caem em captcha: só o sitemap público (nome no endereço), sem foto nem preço."""
    from urllib.parse import unquote
    urls = []
    for i in range(1, 4):
        try:
            sm = get(f"https://br.shein.com/sitemap-products-{i}.xml")
        except Exception:
            break
        urls += re.findall(r"<loc>([^<]+)</loc>", sm)
    nomes = []
    for u in urls:
        slug = unquote(u.rsplit("/", 1)[-1])
        m = re.match(r"(.*)-p-(\d+)\.html", slug)
        if not m:
            continue
        nome = m.group(1).replace("-", " ").strip()
        roupa = r"\b(dress|skirt|blouse|shirt|top|pants|trousers|jeans|shorts|blazer|jacket|coat|cardigan|sweater|vest|jumpsuit|romper|bodysuit|t-shirt|tee|cami|set)\b"
        fora = r"\b(men'?s|man|boys?|girls?|kids?|baby|toddler|boots?|shoes?|sneakers?|sandals?|heels?|bags?|loafers?|flats|pumps|slippers?|cover up|pendant|bead|necklace|earring|ring|bracelet|watch|swim|bikini|bra|panty|lingerie|pajama|sleepwear|plus size|curve|maternity|pet|dog|cat|costume)\b"
        if len(nome.split()) >= 4 and re.search(r"\bwom[ae]n'?s?\b|\bladies\b", nome, re.I) and re.search(roupa, nome, re.I) and not re.search(fora, nome, re.I):
            nomes.append((m.group(2), nome, u))
    random.seed(42)
    random.shuffle(nomes)
    for pid, nome, u in nomes[:limite]:
        yield {"marca": "Shein", "id": pid, "nome": nome, "categoria": "", "preco": "", "preco_lista": "",
               "cor": "", "lancamento": "", "imagem": "", "url": u, "descricao": ""}


def main():
    marca, limite, saida = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    fonte = {"cea": cea, "renner": renner, "hering": hering, "shein": shein}[marca]
    hoje = date.today().isoformat()
    with open(saida, "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=CAMPOS)
        w.writeheader()
        for i, row in enumerate(fonte(limite), 1):
            row["coletado_em"] = hoje
            w.writerow(row)
            f.flush()
            if i % 25 == 0:
                print(f"{marca}: {i}", flush=True)


if __name__ == "__main__":
    main()
