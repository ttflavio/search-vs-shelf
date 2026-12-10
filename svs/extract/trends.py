"""Google Trends (Brasil, últimos 24 meses) para os termos do briefing.

Cada grupo tem até 5 termos e é comparável só dentro do grupo (escala 0-100 do Trends).
Uso: python -m svs.extract.trends data/raw/trends.csv
"""
import sys, time
from datetime import date, timedelta
from pytrends.request import TrendReq

GRUPOS = {
    "estetica": ["quiet luxury", "coquette", "boho", "old money", "clean girl"],
    "peca": ["vestido de linho", "calça pantalona", "barrel jeans", "bermuda de alfaiataria", "sapatilha bailarina"],
    "cor_padrao": ["marrom chocolate", "vermelho cereja", "animal print", "vestido de renda", "estampa de bolinha"],
    "material": ["calça de linho", "jaqueta de couro", "saia de cetim", "blusa de tricô", "vestido de crochê"],
}

fim = date.today()
inicio = fim - timedelta(days=730)
tf = f"{inicio.isoformat()} {fim.isoformat()}"
py = TrendReq(hl="pt-BR", tz=180)

linhas = []
for grupo, termos in GRUPOS.items():
    for tentativa in range(3):
        try:
            py.build_payload(termos, geo="BR", timeframe=tf)
            df = py.interest_over_time()
            break
        except Exception as e:
            print(grupo, "erro:", e, flush=True)
            time.sleep(60 * (tentativa + 1))
    else:
        continue
    for semana, row in df.iterrows():
        for t in termos:
            linhas.append((grupo, t, semana.date().isoformat(), int(row[t])))
    print(grupo, "ok", len(df), "semanas", flush=True)
    time.sleep(20)

with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write("grupo,termo,semana,interesse\n")
    for g, t, s, v in linhas:
        f.write(f'{g},"{t}",{s},{v}\n')
print("linhas:", len(linhas))
