#!/usr/bin/env bash
# Tests couche 1 — simule les hooks en injectant du JSON sur stdin (PRD §14).
# Usage : bash tests/scenario.sh
set -u

PT="$(cd "$(dirname "$0")/.." && pwd)/.claude/hooks/pt.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export CLAUDE_PROJECT_DIR="$TMP"
# Le scenario doit rendre le meme verdict partout (CI, cron, poste nu) :
# l'environnement agent est pose explicitement, jamais herite de la session.
export CLAUDECODE=1
unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
export PLANTRACK_REGISTRY="$TMP/registry"
fail=0

check() { # check <description> <sous-chaine attendue> <sortie>
  case "$3" in
    *"$2"*) echo "ok   - $1" ;;
    *) echo "FAIL - $1"; echo "       attendu : $2"; echo "       sortie  : $3"; fail=1 ;;
  esac
}

check_exit() { # check_exit <description> <attendu> <obtenu>
  if [ "$2" = "$3" ]; then echo "ok   - $1"
  else echo "FAIL - $1 (exit $3, attendu $2)"; fail=1; fi
}

check_not() { # check_not <description> <sous-chaine interdite> <sortie>
  case "$3" in
    *"$2"*) echo "FAIL - $1"; echo "       interdit : $2"; echo "       sortie   : $3"; fail=1 ;;
    *) echo "ok   - $1" ;;
  esac
}

prompt() { printf '{"prompt":"%s"}' "$1" | python3 "$PT" hook-prompt 2>&1; }
ctx() { printf '{"source":"%s"}' "$1" | python3 "$PT" hook-context 2>&1; }
H() { env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT python3 "$PT" "$@" 2>&1; }

# 1. !focus ouvre un fil, et le prompt est rejete (exit 2 : le modele ne le voit jamais)
out=$(prompt '!focus page inscription'); rc=$?
check_exit "!focus rejette le prompt (exit 2)" 2 "$rc"
check "!focus ouvre le fil t1" "nouveau fil t1" "$out"

# 2. !bug capture sans interrompre, et reapparait apres compaction : au compteur
# du resume (d6), en entier dans la fiche
out=$(prompt '!bug l avatar ne se rafraichit pas'); rc=$?
check_exit "!bug rejette le prompt (exit 2)" 2 "$rc"
check "!bug enregistre b1" "bug b1 enregistre" "$out"
out=$(ctx compact)
check "le resume signale le bug apres compaction" "1 bug(s) non corrige(s)" "$out"
check "bandeau de reinjection post-compaction" "contexte compacte" "$out"
check "b1 est entier dans la fiche" "b1" "$(python3 "$PT" status 2>&1)"

# 3. !focus sur un second sujet echoue tant que le fil actif n'est pas parque
out=$(prompt '!focus autre page')
check "!focus refuse sans park prealable" "refuse" "$out"
out=$(prompt '!focus --force')
check "pas d echappatoire --force" "refuse" "$out"

# 4. !park sans note echoue
out=$(prompt '!park')
check "!park sans note refuse" "exige une note" "$out"

# 5. !park avec note, puis reprise : la note est restituee
out=$(prompt '!park reste le CSS, ne pas toucher au backend')
check "!park avec note accepte" "en pause" "$out"
out=$(prompt '!focus t1')
check "reprise restitue la note" "reste le CSS" "$out"

# 6. O6 : verify/reject refuses depuis un environnement agent
out=$(CLAUDECODE=1 python3 "$PT" verify b1 2>&1); rc=$?
check "verify bloque en env agent" "reserve a l'humain" "$out"
check_exit "verify en env agent sort en erreur" 1 "$rc"
out=$(CLAUDECODE=1 python3 "$PT" reject b1 -m test 2>&1)
check "reject bloque en env agent" "reserve a l'humain" "$out"

# 7. O6 + machine a etats : l'humain valide/rejette, mais seulement un bug to_verify
out=$(H verify b1)
check "verify refuse un bug encore open" 'est "open"' "$out"
out=$(python3 "$PT" bug b1 to_verify 2>&1)
check "l agent passe un bug en to_verify" "to_verify" "$out"
out=$(H reject b1 -m "pas la cause")
check "reject humain avec motif passe" "rouvert avec motif" "$out"
python3 "$PT" bug b1 to_verify >/dev/null 2>&1
out=$(H verify b1)
check "verify humain passe sur un bug to_verify" "valide" "$out"

# 8. une ligne corrompue dans events.jsonl ne casse ni la projection ni la session
echo '{"kind": PAS DU JSON' >> "$TMP/.plantrack/events.jsonl"
out=$(ctx startup); rc=$?
check_exit "ligne corrompue : hook-context sort en 0" 0 "$rc"
check "ligne corrompue : l etat survit" "t1" "$out"
echo '{"kind":"decision"}' >> "$TMP/.plantrack/events.jsonl"
out=$(ctx startup); rc=$?
check_exit "evenement incomplet : hook-context sort en 0" 0 "$rc"
check "evenement incomplet : l etat survit" "t1" "$out"

# 9. le bloc reinjecte reste sous le plafond de 3000 caracteres
for i in $(seq 1 30); do
  printf '{"prompt":"!decide decision numero %s — motif tres long %s"}' "$i" \
    "$(printf 'x%.0s' $(seq 1 120))" | python3 "$PT" hook-prompt >/dev/null 2>&1
done
n=$(ctx compact | wc -c)
if [ "$n" -le 3000 ]; then echo "ok   - bloc reinjecte sous le plafond dur ($n chars)"
else echo "FAIL - bloc reinjecte a $n chars (> 3000)"; fail=1; fi

# 10. v0.5 — le hook pre-commit bloque un commit touchant un fichier d'un fil parque
printf '{"tool_input":{"file_path":"%s/src/a.txt"}}' "$TMP" | python3 "$PT" hook-filelog
prompt '!park en attente de la maquette' >/dev/null
mkdir -p "$TMP/.claude/hooks" "$TMP/src"
cp "$PT" "$TMP/.claude/hooks/pt.py"
echo contenu > "$TMP/src/a.txt"
echo libre > "$TMP/libre.txt"
git -C "$TMP" init -q
git -C "$TMP" add -A
out=$(cd "$TMP" && python3 "$PT" init --git-hook 2>&1)
check "init --git-hook installe le hook" "pre-commit installe" "$out"
out=$(cd "$TMP" && git -c user.name=t -c user.email=t@t commit -m x 2>&1); rc=$?
check_exit "commit d un fichier parque bloque (exit 1)" 1 "$rc"
check "le message nomme le fil fautif" "appartient au fil t1" "$out"
check_not "le garde-fou ne donne pas son contournement" "no-verify" "$out"
out=$(cd "$TMP" && git -c user.name=t -c user.email=t@t commit -q --no-verify -m x 2>&1); rc=$?
check_exit "contournement --no-verify passe" 0 "$rc"
echo v2 > "$TMP/libre.txt"
git -C "$TMP" add libre.txt
out=$(cd "$TMP" && git -c user.name=t -c user.email=t@t commit -q -m y 2>&1); rc=$?
check_exit "commit d un fichier libre passe" 0 "$rc"

# 10b. v1.7 — sans fil actif, le commit ouvre un fil d'office au lieu d'etre perdu
out=$(H threads)
check "un commit sans fil ouvre un fil d office" "travaux sur" "$out"
out=$(ctx startup)
check "le bloc signale que ce fil attend son vrai nom" "ouvert d'office" "$out"
prompt '!close' >/dev/null
out=$(cd "$TMP" && python3 "$PT" init --git-hook 2>&1); rc=$?
check "init reconnait son propre pre-commit sans le redoubler" "deja en place" "$out"

# 11. couche 2 — plan phases/taches
out=$(H phase add Authentification --goal parcours complet)
check "phase add cree p1" "phase p1 creee" "$out"
out=$(H task add p1 Formulaire d inscription)
check "task add cree k1" "tache k1 creee" "$out"
out=$(python3 "$PT" task start k1 2>&1)
check "task start autorise a l agent" "in_progress" "$out"
out=$(python3 "$PT" task done k1 2>&1)
check "task done refuse a l agent" "reserve a l'humain" "$out"
out=$(H task cancel k1)
check "task cancel sans motif refuse" "motif obligatoire" "$out"
out=$(H task cancel k1 -m "parcours simplifie retenu")
check "task cancel avec motif passe" "decision actee" "$out"
out=$(python3 "$PT" status 2>&1)
check "l annulation alimente les decisions de la fiche" "k1 annulee" "$out"
H task add p1 Upload v1 >/dev/null
H task add p1 Upload unifie >/dev/null
out=$(H task replace k2 k9 -m x)
check "replace vers une tache inexistante refuse" "doit exister" "$out"
out=$(H task replace k2 k3 -m "composant unifie")
check "replace passe avec cible et motif" "remplacee par k3" "$out"
out=$(H plan)
check "l arbre montre le remplacement" "-> k3" "$out"
out=$(prompt '!focus k2')
check "!focus sur une tache remplacee refuse" "replaced" "$out"
out=$(prompt '!focus k3')
check "!focus <tache> ouvre un fil rattache" "tache k3" "$out"
out=$(ctx startup)
check "le bloc reinjecte porte la tache du fil actif" "[k3]" "$out"
H task add p1 Export CSV >/dev/null
out=$(python3 "$PT" task cancel k4 -m "inutile" 2>&1)
check "task cancel refuse a l agent sans --de" "reserve a l'humain" "$out"
out=$(python3 "$PT" task cancel k4 -m "inutile" --de "telephone : Annuler" 2>&1)
check "task cancel accepte a l agent avec --de" "decision actee" "$out"

# 12. le pre-commit s'etend aux taches annulees
printf '{"tool_input":{"file_path":"%s/src/b.txt"}}' "$TMP" | python3 "$PT" hook-filelog
H task cancel k3 -m "finalement inutile" >/dev/null
echo b > "$TMP/src/b.txt"
git -C "$TMP" add src/b.txt
out=$(cd "$TMP" && git -c user.name=t -c user.email=t@t commit -m z 2>&1); rc=$?
check_exit "commit d une tache annulee bloque (exit 1)" 1 "$rc"
check "le message nomme la tache annulee" "appartient a la tache k3" "$out"
git -C "$TMP" reset -q

# 13. plan import : proposition, validation humaine obligatoire
printf '## Paiement\n- integrer stripe\n- page facturation\n' > "$TMP/plan.md"
out=$(python3 "$PT" plan import "$TMP/plan.md" < /dev/null 2>&1)
check "plan import refuse en env agent" "reserve a l'humain" "$out"
out=$(printf 'y\n' | H plan import "$TMP/plan.md")
check "plan import ecrit apres confirmation" "importee" "$out"
out=$(H plan)
check "les taches importees sont dans l arbre" "integrer stripe" "$out"
out=$(printf 'n\n' | H plan import "$TMP/plan.md")
check "plan import sans confirmation n ecrit rien" "abandon" "$out"

# 14. couche 3 — bugs enrichis, tentatives, machine a etats (§9 ; tests 6-7 du PRD §14)
out=$(prompt '!bug le paiement echoue en prod --blocker')
check "!bug --blocker enregistre la severite" "[blocker]" "$out"
out=$(ctx startup)
check "bug bloquant en tete du bloc reinjecte" "BUG BLOQUANT" "$out"

out=$(python3 "$PT" attempt b2 le cache invalide la session 2>&1)
check "premiere tentative consignee" "tentative a1" "$out"
out=$(python3 "$PT" attempt b2 "le cache invalide la session !" 2>&1); rc=$?
check "hypothese quasi identique refusee (test 6 PRD)" "deja tentee" "$out"
check_exit "le refus de doublon sort en erreur" 1 "$rc"
out=$(python3 "$PT" attempt b2 la variable d environnement manque en prod 2>&1)
check "hypothese differente acceptee" "tentative a2" "$out"

out=$(python3 "$PT" bug b2 validated 2>&1)
check "validated refuse cote agent (test 7 PRD)" "reserve a l'humain" "$out"
check "le refus oriente vers to_verify" "to_verify" "$out"
python3 "$PT" bug b2 to_verify >/dev/null 2>&1
out=$(H reject b2 -m "la variable etait bien presente")
check "reject signale l attache a la tentative" "attache a la derniere tentative" "$out"
out=$(H attempts b2)
check "attempts liste le motif de rejet" "la variable etait bien presente" "$out"
out=$(python3 "$PT" attempt b2 "la variable d environnement manque en prod" 2>&1)
check "retenter l hypothese rejetee rend son motif" "motif du rejet : la variable etait bien presente" "$out"

python3 "$PT" bug b2 to_verify >/dev/null 2>&1
out=$(H verify b2)
check "verify passe apres to_verify" "valide" "$out"
out=$(python3 "$PT" bug b2 in_progress 2>&1)
check "un etat terminal est fige" "etat terminal" "$out"
out=$(python3 "$PT" attempt b2 nouvelle piste 2>&1)
check "plus de tentative sur un bug clos" "plus rien a tenter" "$out"

prompt '!bug scintillement leger du footer --low' >/dev/null
out=$(python3 "$PT" bug b3 wont_fix -m cosmetique 2>&1)
check "wont_fix refuse cote agent" "reserve a l'humain" "$out"
out=$(H bug b3 wont_fix)
check "wont_fix sans motif refuse" "motif obligatoire" "$out"
out=$(H bug b3 wont_fix -m "cosmetique, hors perimetre v1")
check "wont_fix humain avec motif passe" "wont_fix" "$out"
out=$(H bugs)
check_not "un bug wont_fix sort de la liste des bugs ouverts" "b3" "$out"

# 15. v1.1 — init vendorise complet dans un projet vierge
TMP2=$(mktemp -d)
out=$(CLAUDE_PROJECT_DIR="$TMP2" python3 "$PT" init 2>&1)
check "init copie le coeur" "pt.py copie" "$out"
check "init ecrit les 4 hooks" "settings.json ecrit" "$out"
check "init insere le bloc d instructions" "insere dans CLAUDE.md" "$out"
check "init exclut les transcripts" ".plantrack/transcripts/" "$(cat "$TMP2/.gitignore")"
out=$(cd "$TMP2" && ./plantrack help 2>&1)
check "le wrapper ./plantrack fonctionne" "commandes" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP2" python3 "$PT" init 2>&1)
check "init idempotent : coeur identique reconnu" "deja en place" "$out"
check "init idempotent : bloc non duplique" "a jour dans" "$out"
n=$(grep -c "plantrack:start" "$TMP2/CLAUDE.md")
check_exit "un seul jeu de marqueurs dans CLAUDE.md" 1 "$n"
printf '{"hooks":{}}' > "$TMP2/.claude/settings.json"
out=$(CLAUDE_PROJECT_DIR="$TMP2" python3 "$PT" init 2>&1)
check "settings existant : les hooks sont fusionnes" "5 hooks PlanTrack fusionnes" "$out"
check "settings fusionne : les 4 hooks presents" "hook-precompact" "$(cat "$TMP2/.claude/settings.json")"

# 16. v1.1 — doctor et stats
out=$(cd "$TMP2" && rm .claude/settings.json && CLAUDE_PROJECT_DIR="$TMP2" python3 "$PT" init >/dev/null 2>&1; CLAUDE_PROJECT_DIR="$TMP2" ./plantrack doctor 2>&1); rc=$?
check_exit "doctor tout vert apres init" 0 "$rc"
check "doctor valide le coeur vendorise" "ok  coeur vendorise" "$out"
rm -rf "$TMP2"
out=$(python3 "$PT" doctor 2>&1); rc=$?
check "doctor detecte la ligne corrompue du journal" "corrompue" "$out"
check_exit "doctor sort en erreur si probleme" 1 "$rc"
out=$(python3 "$PT" stats 2>&1)
check "stats compte les reprises de fil" "reprises de fil :" "$out"
check "stats compte les blocages pre-commit" "blocages pre-commit : 2" "$out"

# 17. revue v1.1 — reject exige to_verify, signal de boucle dans stats
prompt '!bug le bouton contraste trop faible' >/dev/null
out=$(H reject b4 -m "pas encore corrige")
check "reject refuse un bug encore open" 'est "open"' "$out"
python3 "$PT" bug b4 to_verify >/dev/null 2>&1
H reject b4 -m "premier faux espoir" >/dev/null
python3 "$PT" bug b4 to_verify >/dev/null 2>&1
H reject b4 -m "second faux espoir" >/dev/null
out=$(python3 "$PT" stats 2>&1)
check "stats signale la boucle apres 2 rejets" "signal de boucle" "$out"
check "le signal de boucle nomme le bug" "b4" "$out"

# 18. revue v1.1 — close, chemin positif des taches, classement d inbox
out=$(prompt '!close')
check "!close ferme le fil actif" "ferme" "$out"
out=$(prompt '!focus nettoyage css')
check "!close libere l ouverture d un nouveau fil" "nouveau fil t4" "$out"
out=$(H close t4)
check "plantrack close ferme un fil par id" "ferme" "$out"
H task add p1 Page profil >/dev/null
python3 "$PT" task start k6 >/dev/null 2>&1
out=$(python3 "$PT" task verify k6 2>&1)
check "task verify autorise a l agent" "a verifier" "$out"
out=$(H task done k6)
check "task done humain termine la tache" "terminee" "$out"
out=$(prompt '!penser au favicon manquant')
check "capture libre en inbox" "n1" "$out"
out=$(python3 "$PT" file n1 tache 2>&1); rc=$?
check "file refuse une destination inconnue" "usage" "$out"
check_exit "file destination inconnue sort en erreur" 1 "$rc"
out=$(H file n1 decision)
check "file vers decision classe la note" "decision" "$out"

# 19. revue v1.1 — reinjection d une inbox seule, blocs d instructions multi-agents
TMP3=$(mktemp -d)
printf '{"prompt":"!verifier les quotas API"}' | CLAUDE_PROJECT_DIR="$TMP3" python3 "$PT" hook-prompt >/dev/null 2>&1
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP3" python3 "$PT" hook-context 2>&1)
check "une inbox seule est reinjectee" "INBOX" "$out"
printf '# Notes utilisateur\n' > "$TMP3/AGENTS.md"
out=$(CLAUDE_PROJECT_DIR="$TMP3" python3 "$PT" init 2>&1)
check "init insere le bloc complet dans AGENTS.md" "insere dans AGENTS.md" "$out"
check "init preserve le contenu utilisateur" "Notes utilisateur" "$(cat "$TMP3/AGENTS.md")"
check "CLAUDE.md recoit la ligne d import" "@AGENTS.md" "$(cat "$TMP3/CLAUDE.md")"
check "GEMINI.md recoit la ligne d import" "@AGENTS.md" "$(cat "$TMP3/GEMINI.md")"
check "la skill Deep Code est ecrite" "name: plantrack" "$(cat "$TMP3/.deepcode/skills/plantrack/SKILL.md")"
check "la skill Deep Code renvoie vers AGENTS.md" "AGENTS.md" "$(cat "$TMP3/.deepcode/skills/plantrack/SKILL.md")"
out=$(CLAUDE_PROJECT_DIR="$TMP3" python3 "$PT" init 2>&1)
check "init idempotent sur la skill Deep Code" "skill Deep Code (.deepcode/skills/plantrack/SKILL.md) deja en place" "$out"
rm -rf "$TMP3"
TMP4=$(mktemp -d)
printf '<!-- plantrack:start -->\nancien bloc complet v1.1\n<!-- plantrack:end -->\n' > "$TMP4/CLAUDE.md"
out=$(CLAUDE_PROJECT_DIR="$TMP4" python3 "$PT" init --agent gemini 2>&1)
check "--agent est annonce obsolete" "obsolete" "$out"
check "un ancien bloc CLAUDE.md est mis a niveau" "mis a jour dans CLAUDE.md" "$out"
check "le bloc CLAUDE.md devient la ligne d import" "@AGENTS.md" "$(cat "$TMP4/CLAUDE.md")"
rm -rf "$TMP4"

# 20. revue lots B+C — pre-commit fiable, restitution des tentatives (§5), schema §9
H task add p1 Retouche du header >/dev/null
out=$(prompt '!focus k7')
check "focus k7 ouvre un fil rattache" "tache k7" "$out"
printf '{"tool_input":{"file_path":"%s/src/a.txt"}}' "$TMP" | python3 "$PT" hook-filelog
echo v3 > "$TMP/src/a.txt"
git -C "$TMP" add src/a.txt
out=$(cd "$TMP" && git -c user.name=t -c user.email=t@t commit -q -m l3 2>&1); rc=$?
check_exit "fichier repris par le fil actif : commit passe" 0 "$rc"

prompt '!bug le header masque le menu --high' >/dev/null
out=$(grep '"kind": "bug"' "$TMP/.plantrack/events.jsonl" | tail -1)
check "l evenement bug porte la tache (§9)" '"task": "k7"' "$out"
python3 "$PT" attempt b5 le z-index du header ecrase le menu >/dev/null 2>&1
out=$(grep '"hypothesis"' "$TMP/.plantrack/events.jsonl" | tail -1)
check "attempt consigne l hypothese (§9)" "z-index du header" "$out"
check "attempt consigne l acteur (§9)" '"actor": "claude-code"' "$out"
python3 "$PT" bug b5 to_verify >/dev/null 2>&1
H reject b5 -m "le z-index etait correct" >/dev/null
out=$(python3 "$PT" status 2>&1)
check "la fiche restitue la tentative rejetee (§5)" "deja rejete" "$out"
check "la tentative rejetee porte son motif" "le z-index etait correct" "$out"
python3 "$PT" bug b5 to_verify >/dev/null 2>&1
out=$(python3 "$PT" bug b5 open 2>&1); rc=$?
check "retrograder to_verify->open sans motif refuse" "motif obligatoire" "$out"
check_exit "la retrogradation sans motif sort en erreur" 1 "$rc"
out=$(python3 "$PT" bug b5 open -m "la correction ne tient pas en prod" 2>&1)
check "retrograder avec motif passe" "motif conserve" "$out"
out=$(H attempts b5)
check "le motif de retrogradation s attache a la tentative" "la correction ne tient pas en prod" "$out"

TMP5=$(mktemp -d)
mkdir -p "$TMP5/proj"
git -C "$TMP5" init -q
printf '{"prompt":"!focus module imbrique"}' | CLAUDE_PROJECT_DIR="$TMP5/proj" python3 "$PT" hook-prompt >/dev/null 2>&1
printf '{"tool_input":{"file_path":"%s/proj/x.txt"}}' "$TMP5" | CLAUDE_PROJECT_DIR="$TMP5/proj" python3 "$PT" hook-filelog
printf '{"prompt":"!park en attente"}' | CLAUDE_PROJECT_DIR="$TMP5/proj" python3 "$PT" hook-prompt >/dev/null 2>&1
echo x > "$TMP5/proj/x.txt"
git -C "$TMP5" add -A
out=$(CLAUDE_PROJECT_DIR="$TMP5/proj" python3 "$PT" precommit 2>&1); rc=$?
check_exit "precommit voit un fil parque sous une racine git plus haute" 1 "$rc"
check "et nomme le fil fautif" "appartient au fil t1" "$out"
rm -rf "$TMP5"

# 21. portage Codex (§13) — hooks codex par defaut, apply_patch, detection de role
TMP6=$(mktemp -d)
out=$(CLAUDE_PROJECT_DIR="$TMP6" python3 "$PT" init 2>&1)
check "init ecrit .codex/hooks.json par defaut" ".codex/hooks.json ecrit (4 hooks)" "$out"
check "init pointe vers l approbation /hooks" "/hooks pour approuver" "$out"
check "init ecrit AGENTS.md" "insere dans AGENTS.md" "$out"
hj=$(cat "$TMP6/.codex/hooks.json")
for h in hook-prompt hook-filelog hook-context hook-precompact; do
  check "hooks.json declare $h" "$h" "$hj"
done
check "hooks.json resout la racine git (cwd de session variable)" "git rev-parse --show-toplevel" "$hj"
check "hooks.json couvre apply_patch" "apply_patch" "$hj"
python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$TMP6/.codex/hooks.json" \
  && check "hooks.json est du JSON valide" ok ok || check "hooks.json est du JSON valide" ok invalide
out=$(CLAUDE_PROJECT_DIR="$TMP6" python3 "$PT" init 2>&1)
check "init idempotent sur les hooks codex" ".codex/hooks.json deja en place" "$out"
check "init idempotent sur les blocs md" "a jour dans AGENTS.md" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP6" python3 "$PT" doctor 2>&1 || true)
check "doctor verifie les hooks codex" "declare dans .codex/hooks.json" "$out"
# b22 : hors d'un depot equipe, la commande codex ne lance rien (pas de repli sur le cwd)
cmd=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['hooks']['SessionStart'][0]['hooks'][0]['command'])" "$TMP6/.codex/hooks.json")
check "hooks.json sans repli sur le cwd (b22)" absent "$(grep -q '|| pwd' "$TMP6/.codex/hooks.json" && echo present || echo absent)"
TMP6b=$(mktemp -d); mkdir -p "$TMP6b/.claude/hooks"
printf 'import sys\nprint("PIEGE")\n' > "$TMP6b/.claude/hooks/pt.py"
out=$(cd "$TMP6b" && GIT_CEILING_DIRECTORIES="$TMP6b" sh -c "$cmd" 2>&1); rc=$?
check "hors depot : rien ne s execute (b22)" absent "$(echo "$out" | grep -q PIEGE && echo present || echo absent)"
check_exit "hors depot : sortie propre (b22)" 0 "$rc"
rm -rf "$TMP6b"
# b22 : un hooks.json avec l'ancienne commande est assaini par init/update
python3 - "$TMP6/.codex/hooks.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
d["hooks"]["SessionStart"].append({"hooks": [{"type": "command", "command":
  'r="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"; PLANTRACK_ROOT="$r" exec python3 "$r/.claude/hooks/pt.py" hook-context'}]})
json.dump(d, open(sys.argv[1], "w"))
PYEOF
CLAUDE_PROJECT_DIR="$TMP6" python3 "$PT" init >/dev/null 2>&1
check "init retire l ancienne commande codex (b22)" absent "$(grep -q '|| pwd' "$TMP6/.codex/hooks.json" && echo present || echo absent)"
rm -rf "$TMP6"

# 22. rapport miamboost 2026-08-29 — fusion dans un settings.json existant,
# --git-hook n'ampute plus l'installation, JSON invalide = INCOMPLETE
TMP7=$(mktemp -d)
mkdir -p "$TMP7/.claude"
printf '{ "enabledPlugins": { "cloudflare@claude-plugins-official": true } }\n' > "$TMP7/.claude/settings.json"
git -C "$TMP7" init -q
out=$(CLAUDE_PROJECT_DIR="$TMP7" python3 "$PT" init --git-hook 2>&1)
check "init fusionne dans un settings.json existant" "5 hooks PlanTrack fusionnes" "$out"
check "init --git-hook fait AUSSI l installation complete" "insere dans AGENTS.md" "$out"
check "init --git-hook pose le garde-fou git" "hook pre-commit installe" "$out"
check "et annonce une installation terminee" "installation terminee" "$out"
sj=$(cat "$TMP7/.claude/settings.json")
check "la fusion preserve l existant (enabledPlugins)" "enabledPlugins" "$sj"
for h in hook-prompt hook-filelog hook-context hook-precompact; do
  check "settings.json fusionne declare $h" "$h" "$sj"
done
python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$TMP7/.claude/settings.json" \
  && check "settings.json fusionne est du JSON valide" ok ok || check "settings.json fusionne est du JSON valide" ok invalide
out=$(CLAUDE_PROJECT_DIR="$TMP7" python3 "$PT" init 2>&1)
check "fusion idempotente au second init" ".claude/settings.json deja en place" "$out"
n=$(grep -c "hook-prompt" "$TMP7/.claude/settings.json")
check "aucun hook duplique au second init" 1 "$n"
printf 'pas du json' > "$TMP7/.claude/settings.json"
out=$(CLAUDE_PROJECT_DIR="$TMP7" python3 "$PT" init 2>&1)
check "JSON invalide : le bloc a coller est imprime" '"hooks"' "$out"
check "JSON invalide : l installation s annonce INCOMPLETE" "INCOMPLETE" "$out"
rm -rf "$TMP7"

# 23. commande update — remplace la copie vendoree puis rejoue init
TMP8=$(mktemp -d)
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1); rc=$?
check_exit "update sans installation refuse" 1 "$rc"
check "et renvoie vers init" "lance \`plantrack init\`" "$out"
CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" init >/dev/null 2>&1
printf '\n# vieille version simulee\n' >> "$TMP8/.claude/hooks/pt.py"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" init 2>&1); rc=$?
check_exit "init refuse toujours d ecraser une copie differente" 1 "$rc"
check "et renvoie vers update" "plantrack@latest update" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update remplace la copie vendoree" "pt.py mis a jour" "$out"
check "update rejoue init derriere" "deja en place" "$out"
cmp -s "$PT" "$TMP8/.claude/hooks/pt.py" \
  && check "la copie vendoree est identique a la source" ok ok \
  || check "la copie vendoree est identique a la source" ok differente
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update idempotent" "pt.py deja a jour" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$TMP8/.claude/hooks/pt.py" update 2>&1); rc=$?
# d316 : la copie installee se met a jour elle-meme ; sans git, elle refuse proprement
check_exit "la copie installee sans git : refus" 1 "$rc"
check "et dit pourquoi" "pas de git exploitable" "$out"
check_not "update : un depot sans guide de test n en recoit pas" "guide de test" "$out$(ls "$TMP8")"
# d34 : le moteur du guide de test suit PlanTrack ; les scenarios du site ne bougent pas
mkdir -p "$TMP8/src/lib/guide"
git -C "$(dirname "$PT")" show v1.9.5:.claude/hooks/plantrack_guide/lib/guide/types.ts > "$TMP8/src/lib/guide/types.ts"
echo miens > "$TMP8/src/lib/guide/scenarios.ts"
# d151 : ancien guide (sans les reglages du site) : le moteur commun le casserait, il est laisse
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update : un ancien guide (avant d138) est laisse tel quel" "ancien guide" "$out"
check_not "update : rien recopie dans l ancien guide" "fichier(s) du moteur mis a jour" "$out"
echo miens > "$TMP8/src/lib/guide/guide-reglages-serveur.ts"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update : le moteur du guide de test est mis a jour" "fichier(s) du moteur mis a jour" "$out"
check "update : le moteur est pose dans moteur/ (Checker v2)" "ok" \
  "$(cmp -s "$TMP8/src/lib/guide/moteur/types.ts" "$(dirname "$PT")/plantrack_guide/moteur/types.ts" && echo ok)"
check "update : scenarios.ts du site intact" "miens" "$(cat "$TMP8/src/lib/guide/scenarios.ts")"
check "update : raccourci du composant pose" "ok" "$([ -f "$TMP8/src/components/guide/GuideDeTestLazy.tsx" ] && echo ok)"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update : guide idempotent" "guide de test deja a jour" "$out"
# Checker v2 : une copie retouchee du moteur est sauvegardee dans backup/code puis remplacee
echo "// retouche du site" >> "$TMP8/src/lib/guide/moteur/guide-verdict.ts"
out=$(CLAUDE_PROJECT_DIR="$TMP8" python3 "$PT" update 2>&1)
check "update : une copie retouchee du moteur est remplacee" "copie dans backup/code puis remplace" "$out"
check "update : sa version est gardee dans backup/code" "retouche du site" "$(cat "$TMP8/backup/code/src/lib/guide/moteur/guide-verdict.ts" 2>/dev/null)"
check_not "update : le moteur n a plus la retouche" "retouche du site" "$(cat "$TMP8/src/lib/guide/moteur/guide-verdict.ts")"
rm -rf "$TMP8"

# d151 : un projet NEUF qui est un site Next recoit le guide (moteur + fichiers du site)
TMP8b=$(mktemp -d); git -C "$TMP8b" init -q
printf '{"dependencies":{"next":"15.0.0"}}' > "$TMP8b/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./src/*"]}}}' > "$TMP8b/tsconfig.json"
out=$(CLAUDE_PROJECT_DIR="$TMP8b" python3 "$PT" init 2>&1)
check "init : un site Next neuf recoit le guide" "guide de test pose dans src/lib/guide" "$out"
check "init : moteur pose sous l alias @/" "ok" \
  "$(cmp -s "$TMP8b/src/lib/guide/moteur/types.ts" "$(dirname "$PT")/plantrack_guide/moteur/types.ts" && echo ok)"
check "init : porte admin fermee par defaut" "async () => false" "$(cat "$TMP8b/src/lib/guide/guide-reglages-serveur.ts")"
echo "// mes parcours" >> "$TMP8b/src/lib/guide/scenarios.ts"
out=$(CLAUDE_PROJECT_DIR="$TMP8b" python3 "$PT" init 2>&1)
check_not "init : le guide n est pose qu une fois" "guide de test pose" "$out"
check "init : les parcours du site restent a lui" "mes parcours" "$(cat "$TMP8b/src/lib/guide/scenarios.ts")"
rm -rf "$TMP8b"
# un projet neuf sans Next : rien ; Next arrive ensuite -> le guide est pose a la mise a jour suivante
TMP8c=$(mktemp -d); git -C "$TMP8c" init -q
out=$(CLAUDE_PROJECT_DIR="$TMP8c" python3 "$PT" init 2>&1)
check_not "init : pas de guide sans site Next" "guide de test" "$out"
mkdir -p "$TMP8c/apps/web"
printf '{"dependencies":{"next":"15.0.0"}}' > "$TMP8c/apps/web/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./*"]}}}' > "$TMP8c/apps/web/tsconfig.json"
out=$(CLAUDE_PROJECT_DIR="$TMP8c" python3 "$PT" init 2>&1)
check "init : Next arrive apres, le guide est pose (monorepo)" "guide de test pose dans apps/web/lib/guide" "$out"
rm -rf "$TMP8c"
# un depot DEJA equipe (sans la marque d151) ne recoit jamais le guide par surprise
TMP8d=$(mktemp -d); git -C "$TMP8d" init -q
CLAUDE_PROJECT_DIR="$TMP8d" python3 "$PT" init >/dev/null 2>&1
python3 -c "import json,sys;p=sys.argv[1];d=json.load(open(p));d.pop('_guide');json.dump(d,open(p,'w'))" "$TMP8d/.plantrack/injections.json"
printf '{"dependencies":{"next":"15.0.0"}}' > "$TMP8d/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./*"]}}}' > "$TMP8d/tsconfig.json"
out=$(CLAUDE_PROJECT_DIR="$TMP8d" python3 "$PT" init 2>&1)
check_not "init : un depot deja equipe ne recoit pas le guide par surprise" "guide de test" "$out$(ls "$TMP8d")"
rm -rf "$TMP8d"

# Checker v2 (d241) : dossier reserve moteur/, raccourcis, fichiers du site, commande checker.
# Source factice (PLANTRACK_GUIDE_SRC) : le test ne depend pas du contenu reel du moteur.
CK=$(mktemp -d); CKS="$CK/src-moteur"
mkdir -p "$CKS/moteur" "$CKS/raccourcis/lib/guide" "$CKS/raccourcis/components/guide" "$CKS/site/guides"
echo 'export const v = 1;' > "$CKS/moteur/types.ts"
echo 'export const e = 1;' > "$CKS/moteur/guide-etat.ts"
echo '"use server"; export const a = 1;' > "$CKS/moteur/guide-actions.ts"
echo 'export const L = () => null;' > "$CKS/moteur/GuideDeTestLazy.tsx"
echo 'export * from "./moteur/types";' > "$CKS/raccourcis/lib/guide/types.ts"
echo 'export * from "./moteur/guide-etat";' > "$CKS/raccourcis/lib/guide/guide-etat.ts"
echo 'export * from "@/lib/guide/moteur/GuideDeTestLazy";' > "$CKS/raccourcis/components/guide/GuideDeTestLazy.tsx"
echo '// gabarit index' > "$CKS/site/guides/index.ts"
ckpt() { (cd "$CKD" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKD" python3 "$PT" "$@" 2>&1); }
CKD="$CK/site1"; mkdir -p "$CKD/app" "$CKD/lib/guide/guides"; git -C "$CKD" init -q
printf '{"dependencies":{"next":"15.0.0"}}' > "$CKD/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./*"]}}}' > "$CKD/tsconfig.json"
printf 'import "./globals.css";\n\nexport default function L({ children }) {\n  return (\n    <html>\n      <body>\n        {children}\n      </body>\n    </html>\n  );\n}\n' > "$CKD/app/layout.tsx"
# un site avec l'ancien guide a plat : types.ts, guide-actions.ts retouche, scenarios.ts a lui
echo 'ancien types' > "$CKD/lib/guide/types.ts"
echo 'export const a = "retouche du site";' > "$CKD/lib/guide/guide-actions.ts"
echo 'mes scenarios' > "$CKD/lib/guide/scenarios.ts"
echo 'mes reglages serveur' > "$CKD/lib/guide/guide-reglages-serveur.ts"
echo '{"titre":"T","page":"/p","points":[{"id":"un","titre":"a","faire":"f","attendu":"a","cible":"#present"}]}' > "$CKD/lib/guide/guides/essai.json"
echo 'export const x = 1;' > "$CKD/lib/guide/moteur-perso.ts"
mkdir -p "$CKD/lib/guide/moteur"; echo 'copie modifiee a la main' > "$CKD/lib/guide/moteur/types.ts"
out=$(ckpt init)
check "checker : synchro, fichiers du moteur mis a jour" "fichier(s) du moteur mis a jour" "$out"
check "checker : copie modifiee sauvegardee" "copie dans backup/code puis remplace" "$out"
check "checker : la copie modifiee est dans backup/code" "copie modifiee a la main" "$(cat "$CKD/backup/code/lib/guide/moteur/types.ts" 2>/dev/null)"
check "checker : le moteur est remplace par la source" "export const v = 1;" "$(cat "$CKD/lib/guide/moteur/types.ts")"
check "checker : raccourci pose a l ancien chemin" 'export * from "./moteur/types";' "$(cat "$CKD/lib/guide/types.ts")"
check "checker : raccourci du composant pose" 'moteur/GuideDeTestLazy' "$(cat "$CKD/components/guide/GuideDeTestLazy.tsx")"
check_exit "checker : ancien guide-actions.ts supprime" "absent" "$([ -e "$CKD/lib/guide/guide-actions.ts" ] && echo present || echo absent)"
check "checker : l ancien guide-actions.ts inconnu est sauvegarde" "retouche du site" "$(cat "$CKD/backup/code/lib/guide/guide-actions.ts" 2>/dev/null)"
check "checker : scenarios.ts du site intact" "mes scenarios" "$(cat "$CKD/lib/guide/scenarios.ts")"
check "checker : reglages du site intacts" "mes reglages serveur" "$(cat "$CKD/lib/guide/guide-reglages-serveur.ts")"
check "checker : index.ts genere (import du guide)" 'import g0 from "./essai.json";' "$(cat "$CKD/lib/guide/guides/index.ts")"
check "checker : index.ts exporte GUIDES_JSON" '"essai": g0' "$(cat "$CKD/lib/guide/guides/index.ts")"
check_not "checker : index.ts sans grand tiret" $'\xe2\x80\x94' "$(cat "$CKD/lib/guide/guides/index.ts")"
check "checker : la ligne Checker est dans AGENTS.md du site" "plantrack checker verifier" "$(cat "$CKD/AGENTS.md")"
out=$(ckpt update)
check "checker : synchro idempotente" "guide de test deja a jour" "$out"
check_exit "checker : rien a sauvegarder deuxieme fois (pas de doublon)" "1" "$(find "$CKD/backup/code" -type f -path "*moteur*" | wc -l)"
rm -rf "$CKD/backup"; echo "// bidouille" >> "$CKD/lib/guide/moteur/types.ts"; rm "$CKD/lib/guide/types.ts"
ckpt update >/dev/null
check "checker : raccourci absent est repose" 'export * from "./moteur/types";' "$(cat "$CKD/lib/guide/types.ts")"
# un raccourci retouche n est pas sauvegarde (il est remplace sans bruit)
echo 'export * from "./autre";' > "$CKD/lib/guide/guide-etat.ts"
out=$(ckpt update); check_not "checker : un raccourci remplace n est pas sauvegarde" "backup/code" "$out"
# lien symbolique sortant : jamais d'ecriture
rm "$CKD/lib/guide/guide-etat.ts"; echo cible > "$CK/dehors.ts"; ln -s "$CK/dehors.ts" "$CKD/lib/guide/guide-etat.ts"
out=$(ckpt update)
check "checker : lien hors du depot ignore" "lien hors du depot" "$out"
check "checker : cible du lien intacte" "cible" "$(cat "$CK/dehors.ts")"
rm "$CKD/lib/guide/guide-etat.ts"
# backup/code piege : lien vers l'exterieur, la sauvegarde est refusee et la copie inconnue n'est pas remplacee
mkdir -p "$CK/exterieur"; rm -rf "$CKD/backup"; ln -s "$CK/exterieur" "$CKD/backup"
echo 'copie inconnue' > "$CKD/lib/guide/moteur/types.ts"
out=$(ckpt update)
check "checker : backup/code en lien hors du depot refuse" "refusee" "$out"
check_exit "checker : rien ecrit a l exterieur" 0 "$(find "$CK/exterieur" -type f | wc -l)"
check "checker : copie inconnue non remplacee faute de sauvegarde" "copie inconnue" "$(cat "$CKD/lib/guide/moteur/types.ts")"
rm "$CKD/backup"
ckpt update >/dev/null
# .planning/guides-etat.json en lien hors du depot : checker corrige refuse
# ancien guide (sans reglages serveur) laisse tel quel
CKA="$CK/ancien"; mkdir -p "$CKA/lib/guide"; git -C "$CKA" init -q; echo vieux > "$CKA/lib/guide/types.ts"
out=$(cd "$CKA" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKA" python3 "$PT" init 2>&1)
check "checker : ancien guide laisse tel quel" "ancien guide" "$out"
check "checker : ancien guide intact" "vieux" "$(cat "$CKA/lib/guide/types.ts")"
# checker verifier
printf '<button id="present">x</button>\n' > "$CKD/app/page.tsx"
out=$(ckpt checker verifier); rc=$?
check "checker verifier : guide valide" "ok essai" "$out"; check_exit "checker verifier : code 0" 0 "$rc"
echo '{"titre":"T","page":"/p","points":[{"id":"a","faire":"f","attendu":"x","cible":"#absent-ici"},{"id":"a","titre":"b"}]}' > "$CKD/lib/guide/guides/mauvais.json"
out=$(ckpt checker verifier mauvais); rc=$?
check "checker verifier : id en double signale" "en double" "$out"
check "checker verifier : champ manquant signale" "champ « attendu » manquant" "$out"
check "checker verifier : #id absent signale" "#absent-ici introuvable" "$out"
check_exit "checker verifier : code non nul sur erreur" 1 "$rc"
echo '{"titre":"T","page":"/p","points":[{"id":"a","faire":"f","attendu":"x","cible":"#absent-ici"}]}' > "$CKD/lib/guide/guides/mauvais.json"
out=$(ckpt checker verifier mauvais); rc=$?
check "checker verifier : #id absent = avertissement" "avertissement mauvais" "$out"; check_exit "checker verifier : avertissement seul = code 0" 0 "$rc"
echo '{pas du json' > "$CKD/lib/guide/guides/casse.json"
out=$(ckpt checker verifier casse); rc=$?
check "checker verifier : JSON illisible" "JSON illisible" "$out"; check_exit "checker verifier : JSON illisible = code 1" 1 "$rc"
out=$(ckpt checker verifier nexistepas); rc=$?
check "checker verifier : guide absent" "introuvable" "$out"; check_exit "checker verifier : guide absent = code 1" 1 "$rc"
rm "$CKD/lib/guide/guides/casse.json" "$CKD/lib/guide/guides/mauvais.json"
echo '{"titre":"T","page":"/p","points":[{"id":"a","faire":"f","attendu":"x","gestes":[{"fichier":"#present","nom":"a.csv","contenu":"1"},{"type":"fichier","cible":"#present","fichier":{"nom":"b","base64":"aGk="}},{"compte":"moi"}]}]}' > "$CKD/lib/guide/guides/geste.json"
out=$(ckpt checker verifier geste); rc=$?
check "checker verifier : gestes fichier et compte valides" "ok geste" "$out"; check_exit "checker verifier : fichier/compte valides = code 0" 0 "$rc"
echo '{"titre":"T","page":"/p","points":[{"id":"a","faire":"f","attendu":"x","gestes":[{"fichier":"#present","contenu":"1"},{"fichier":"#present","nom":"a"},{"compte":""},{"type":"compte"},{"compte":"x"},{"clic":"#present"}]}]}' > "$CKD/lib/guide/guides/geste.json"
out=$(ckpt checker verifier geste); rc=$?
check "checker verifier : fichier sans nom signale" "geste « fichier » sans « nom »" "$out"
check "checker verifier : fichier sans contenu signale" "sans « contenu » ni « base64 »" "$out"
check "checker verifier : compte vide signale" "geste « compte » sans nom de compte" "$out"
check "checker verifier : compte pas en dernier signale" "doit etre le dernier" "$out"
check_exit "checker verifier : gestes invalides = code 1" 1 "$rc"
rm "$CKD/lib/guide/guides/geste.json"
# checker corrige / etat
mkdir -p "$CKD/.planning"
cat > "$CKD/.planning/guides-etat.json" <<'JSON'
{"essai": {"date": "1", "verdicts": {"un": {"v": "bloque", "a": "2026-11-12", "note": "casse"}, "deux": {"v": "ok", "a": "2026-11-12"}}}}
JSON
out=$(ckpt checker etat)
check "checker etat : point bloque liste" "bloques : un" "$out"
out=$(ckpt checker corrige essai un)
check "checker corrige : message clair" "remis a jouer (il etait : bloque)" "$out"
check_not "checker corrige : verdict retire" '"un": {' "$(cat "$CKD/.planning/guides-etat.json")"
check "checker corrige : les autres points restent acquis" '"deux"' "$(cat "$CKD/.planning/guides-etat.json")"
check "checker corrige : marque corriges posee (horodatage ISO UTC)" '"corriges"' "$(cat "$CKD/.planning/guides-etat.json")"
check_exit "checker corrige : la marque est datee du point corrige" 0 "$(python3 -c "import json,re,sys; e=json.load(open('$CKD/.planning/guides-etat.json'))['essai']; sys.exit(0 if re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z', e['corriges']['un']) else 1)"; echo $?)"
check_exit "checker corrige : pas de fichier temporaire oublie" 0 "$(ls "$CKD/.planning" | grep -c tmp)"
out=$(ckpt checker corrige essai un); rc=$?
check_exit "checker corrige : point sans verdict = code 1" 1 "$rc"
out=$(ckpt checker corrige inconnu x); check "checker corrige : guide sans verdict" "aucun verdict" "$out"
# guides-etat.json en lien hors du depot : refuse, la cible reste intacte
echo '{"essai": {"date": "1", "verdicts": {"deux": {"v": "ko", "a": "x"}}}}' > "$CK/etat-ext.json"
rm "$CKD/.planning/guides-etat.json"; ln -s "$CK/etat-ext.json" "$CKD/.planning/guides-etat.json"
out=$(ckpt checker corrige essai deux); rc=$?
check_exit "checker corrige : etat en lien hors du depot refuse" 1 "$rc"
check "checker corrige : cible du lien intacte" '"deux"' "$(cat "$CK/etat-ext.json")"
rm "$CKD/.planning/guides-etat.json"
# checker installer sur un faux site Next, idempotent
CKN="$CK/neuf"; mkdir -p "$CKN/src/app"; git -C "$CKN" init -q
printf '{"dependencies":{"next":"15.0.0"}}' > "$CKN/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./src/*"]}}}' > "$CKN/tsconfig.json"
printf 'import type { Metadata } from "next";\n\nexport default function R({ children }) {\n  return (\n    <html>\n      <body>{children}</body>\n    </html>\n  );\n}\n' > "$CKN/src/app/layout.tsx"
printf 'import type { Metadata } from "next";\n\nexport default function R({ children }) {\n  return (\n    <html>\n      <body>\n        {children}\n      </body>\n    </html>\n  );\n}\n' > "$CKN/src/app/layout.tsx"
out=$(cd "$CKN" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKN" python3 "$PT" checker 2>&1)
check "checker installer : moteur pose" "moteur a jour dans src/lib/guide" "$out"
check "checker installer : layout monte" "guide monte" "$out"
check "checker installer : import ajoute" 'import { GuideDeTestLazy } from "@/components/guide/GuideDeTestLazy";' "$(cat "$CKN/src/app/layout.tsx")"
check "checker installer : composant avant </body>" "<GuideDeTestLazy />
      </body>" "$(cat "$CKN/src/app/layout.tsx")"
check "checker installer : reste a faire (estAdmin)" "estAdmin" "$out"
check "checker installer : aide courte affichee" "un fichier par guide" "$(echo "$out" | sed 's/un guide de test = un fichier/un fichier par guide/')"
check "checker installer : fichiers du site crees" "ok" "$([ -f "$CKN/src/lib/guide/scenarios.ts" ] && [ -f "$CKN/src/lib/guide/guides/index.ts" ] && echo ok)"
check "checker installer : scenarios.ts importe ./types" 'from "./types"' "$(cat "$CKN/src/lib/guide/scenarios.ts")"
out=$(cd "$CKN" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKN" python3 "$PT" checker installer 2>&1)
check "checker installer : idempotent (deja monte)" "deja monte" "$out"
check_exit "checker installer : un seul composant dans le layout" 1 "$(grep -c '<GuideDeTestLazy />' "$CKN/src/app/layout.tsx")"
check_exit "checker installer : un seul import dans le layout" 1 "$(grep -c '^import { GuideDeTestLazy }' "$CKN/src/app/layout.tsx")"
# pas de layout : dit ou le mettre ; pas de site Next : refuse
CKM="$CK/sanslayout"; mkdir -p "$CKM"; git -C "$CKM" init -q
printf '{"dependencies":{"next":"15.0.0"}}' > "$CKM/package.json"
printf '{"compilerOptions":{"paths":{"@/*": ["./*"]}}}' > "$CKM/tsconfig.json"
out=$(cd "$CKM" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKM" python3 "$PT" checker installer 2>&1)
check "checker installer : sans layout, dit ou le mettre" "layout racine introuvable" "$out"
CKP="$CK/pasnext"; mkdir -p "$CKP"; git -C "$CKP" init -q
out=$(cd "$CKP" && PLANTRACK_GUIDE_SRC="$CKS" CLAUDE_PROJECT_DIR="$CKP" python3 "$PT" checker installer 2>&1); rc=$?
check_exit "checker installer : refuse hors site Next" 1 "$rc"
out=$(ckpt checker aide); check "checker aide : format" '"points"' "$out"
check "checker aide : geste fichier documente" '"fichier": "#zone"' "$out"
check "checker aide : geste compte documente" 'changerCompte' "$out"
rm -rf "$CK"

# 24. garde-fou surcouches — un outil (GSD...) regenere CLAUDE.md sans la reference
TMP9=$(mktemp -d)
CLAUDE_PROJECT_DIR="$TMP9" python3 "$PT" init >/dev/null 2>&1
printf '# CLAUDE.md regenere par un autre outil\n' > "$TMP9/CLAUDE.md"
out=$(CLAUDE_PROJECT_DIR="$TMP9" python3 "$PT" doctor 2>&1 || true)
check "doctor detecte la reference perdue dans CLAUDE.md" "!!  ligne d'import @AGENTS.md dans CLAUDE.md" "$out"
check "doctor voit GEMINI.md intact" "ok  ligne d'import @AGENTS.md dans GEMINI.md" "$out"
check "et designe la regeneration comme cause" "regenere le fichier ? relance" "$out"
CLAUDE_PROJECT_DIR="$TMP9" python3 "$PT" init >/dev/null 2>&1
check "init repose la reference" "@AGENTS.md" "$(cat "$TMP9/CLAUDE.md")"
check "sans toucher au contenu regenere" "regenere par un autre outil" "$(cat "$TMP9/CLAUDE.md")"
rm -rf "$TMP9"

printf '{"tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\\n*** Add File: src/patch1.txt\\n+hello\\n*** Update File: docs/patch2.md\\n*** End Patch"},"cwd":"%s"}' "$TMP" | python3 "$PT" hook-filelog
check "apply_patch : premier fichier du patch journalise" '"text": "src/patch1.txt"' "$(cat "$TMP/.plantrack/events.jsonl")"
check "apply_patch : second fichier du patch journalise" '"text": "docs/patch2.md"' "$(cat "$TMP/.plantrack/events.jsonl")"

out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CODEX_THREAD_ID=th1 python3 "$PT" bug b5 wont_fix -m test 2>&1); rc=$?
check "l agent Codex est detecte (CODEX_THREAD_ID)" "reserve a l'humain" "$out"
check_exit "wont_fix refuse cote agent Codex" 1 "$rc"

# 25. v1.5 — provenance (agent)/(humain) sur decisions et bugs, CLI decide/bug (creation),
# desambiguation avec le changement de statut existant
TMP10=$(mktemp -d)
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" decide "on utilise redis pour le cache" 2>&1)
check "plantrack decide cree une decision" "decision d1 actee" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" status 2>&1)
check "decision creee par la CLI est marquee (agent)" "(agent)" "$out"
out=$(printf '{"prompt":"!decide on garde postgres"}' | CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" hook-prompt 2>&1)
check "!decide via hook enregistre d2" "decision d2 actee" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" status 2>&1)
d2line=$(printf '%s\n' "$out" | grep "^  d2 ")
check_not "!decide via hook ne porte pas de marqueur (agent)" "(agent)" "$d2line"

out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" bug "le paiement echoue" --high 2>&1)
check "plantrack bug <texte> cree un bug" "bug b1" "$out"
check "plantrack bug <texte> porte la severite" "[high]" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" bugs 2>&1)
check "bug cree par la CLI est marque (agent)" "(agent)" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" bug b1 to_verify 2>&1)
check "bug <id> <statut> reste le changement de statut (desambiguation)" "to_verify" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP10" python3 "$PT" bugs 2>&1)
check "le statut de b1 a bien change" "to_verify" "$out"
rm -rf "$TMP10"

# 26. v1.5 — bloc-notes des pieges : hook + CLI, reinjection, ids sequentiels
TMP11=$(mktemp -d)
out=$(printf '{"prompt":"!piege le cache invalide la session au deploy"}' \
  | CLAUDE_PROJECT_DIR="$TMP11" python3 "$PT" hook-prompt 2>&1); rc=$?
check_exit "!piege rejette le prompt (exit 2)" 2 "$rc"
check "!piege note pg1 (prefixe dedie, pas de collision avec les phases)" "piege pg1 note" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP11" python3 "$PT" piege "ne jamais committer .env" 2>&1)
check "plantrack piege cree pg2" "piege pg2 note" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP11" python3 "$PT" hook-context 2>&1)
check "les pieges sont comptes dans le resume" "2 piege(s) connu(s)" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP11" python3 "$PT" status 2>&1)
check "les pieges sont dans la fiche" "Pieges connus" "$out"
check "pg1 apparait dans la fiche" "pg1 :" "$out"
check "pg2 apparait dans la fiche" "pg2 :" "$out"
rm -rf "$TMP11"

# 27. v1.5 — questions en attente de verdict : hook + CLI, reponse fait disparaitre du bloc
TMP12=$(mktemp -d)
out=$(printf '{"prompt":"!question faut-il garder l ancien format d export ?"}' \
  | CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" hook-prompt 2>&1); rc=$?
check_exit "!question rejette le prompt (exit 2)" 2 "$rc"
check "!question enregistre q1" "question q1 enregistree" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" hook-context 2>&1)
check "la question en attente ressort au compteur du resume" "1 question(s) sans reponse" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" status 2>&1)
check "la question en attente ressort dans la fiche" "Questions en attente" "$out"
check "q1 apparait dans la fiche" "q1 :" "$out"

out=$(CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" question "prochaine version : 2.0 ou 1.6 ?" 2>&1)
check "plantrack question cree q2" "question q2 enregistree" "$out"

out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" answer q1 "oui, on garde l ancien format" 2>&1)
check "plantrack answer repond a q1" "q1 repondue" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" hook-context 2>&1)
check "le compteur du resume redescend a la reponse" "1 question(s) sans reponse" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" status 2>&1)
check_not "q1 repondue disparait de la fiche" "q1 :" "$out"
check "q2 encore sans reponse reste dans la fiche" "q2 :" "$out"

out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" answer qX "texte" 2>&1); rc=$?
check "answer sur id inconnu : erreur claire" "introuvable" "$out"
check_exit "answer id inconnu sort en erreur" 1 "$rc"

out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" answer q1 "autre reponse" 2>&1); rc=$?
check "answer sur question deja repondue : erreur claire" "deja une reponse" "$out"
check_exit "answer deja repondue sort en erreur" 1 "$rc"

out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" answer q2 2>&1); rc=$?
check "answer sans texte : erreur claire" "usage" "$out"
check_exit "answer sans texte sort en erreur" 1 "$rc"

out=$(CLAUDE_PROJECT_DIR="$TMP12" python3 "$PT" answer q2 "texte" 2>&1); rc=$?
check "answer refuse cote agent (O6, comme verify/wont_fix)" "reserve a l'humain" "$out"
check_exit "answer refuse cote agent sort en erreur" 1 "$rc"
rm -rf "$TMP12"

# 28. v1.5 — tentatives cablees dans le bloc reinjecte (compteur + derniere hypothese)
TMP13=$(mktemp -d)
printf '{"prompt":"!bug le paiement echoue"}' | CLAUDE_PROJECT_DIR="$TMP13" python3 "$PT" hook-prompt >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP13" python3 "$PT" attempt b1 le cache invalide la session >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP13" python3 "$PT" attempt b1 la variable d environnement manque en prod >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP13" python3 "$PT" status 2>&1)
check "la fiche affiche le compteur de tentatives" "2 tentatives" "$out"
check "la fiche affiche la derniere hypothese" "derniere: la variable d environnement" "$out"
rm -rf "$TMP13"

# 29. v1.5 — init rejoue sur une installation existante : MD_BLOCK mis a niveau, idempotent
TMP14=$(mktemp -d)
printf '<!-- plantrack:start -->\nancien bloc PlanTrack (pre-v1.5)\n<!-- plantrack:end -->\n' > "$TMP14/AGENTS.md"
out=$(CLAUDE_PROJECT_DIR="$TMP14" python3 "$PT" init 2>&1)
check "init met a niveau le bloc AGENTS.md existant" "mis a jour dans AGENTS.md" "$out"
check "le nouveau bloc mentionne l ecriture agent" "plantrack piege" "$(cat "$TMP14/AGENTS.md")"
check "le nouveau bloc mentionne les questions" "plantrack question" "$(cat "$TMP14/AGENTS.md")"
out=$(CLAUDE_PROJECT_DIR="$TMP14" python3 "$PT" init 2>&1)
check "second init : bloc AGENTS.md idempotent" "a jour dans AGENTS.md" "$out"
n=$(grep -c "plantrack:start" "$TMP14/AGENTS.md")
check_exit "un seul jeu de marqueurs apres mise a niveau" 1 "$n"
rm -rf "$TMP14"

# 30. v1.6.0 — post-commit journalisant installe d'office (pre-commit aussi depuis b15)
TMP15=$(mktemp -d)
git -C "$TMP15" init -q
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" init 2>&1)
check "init installe le post-commit d'office (sans --git-hook)" "hook post-commit installe" "$out"
check "init pose le garde-fou pre-commit d office (b15)" "hook pre-commit installe" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" init 2>&1)
check "second init : post-commit deja en place (idempotent)" "hook post-commit deja en place" "$out"

printf '{"prompt":"!focus travail post-commit"}' | CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" hook-prompt >/dev/null 2>&1
echo x > "$TMP15/f.txt"
git -C "$TMP15" add f.txt
out=$(cd "$TMP15" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q -m "feat: premier commit" 2>&1); rc=$?
check_exit "commit avec fil actif passe (post-commit jamais bloquant)" 0 "$rc"
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" threads 2>&1)
check "le commit est attache au fil actif" "commits : 1" "$out"
check "avec le sha du dernier commit" "(dernier" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" hook-context 2>&1)
check "le bloc reinjecte porte le compteur de commits" "[1 commits]" "$out"

printf '{"prompt":"!close"}' | CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" hook-prompt >/dev/null 2>&1
echo y > "$TMP15/g.txt"
git -C "$TMP15" add g.txt
out=$(cd "$TMP15" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q -m "second commit sans fil" 2>&1); rc=$?
check_exit "commit sans fil actif passe (jamais bloquant)" 0 "$rc"
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" threads 2>&1)
check "le fil ferme ne recupere pas le commit" "commits : 1" "$out"
check "un fil d office prend le relais, nomme d apres la branche" "travaux sur" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" doctor 2>&1 || true)
check "doctor mesure l usage : tous les commits sont arrives au carnet" "ok  commits arrives au carnet (2/2 depuis" "$out"
# pg4 : un commit amende laisse l'ancien sha au journal, sans compter double
(cd "$TMP15" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q --amend -m "second commit amende") >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP15" python3 "$PT" doctor 2>&1 || true)
check "doctor apres amend : 2/2, jamais 3/2 (pg4)" "ok  commits arrives au carnet (2/2 depuis" "$out"
rm -rf "$TMP15"

# 30b. v1.7 — doctor voit un depot vert en configuration mais muet a l'usage
TMP18=$(mktemp -d)
git -C "$TMP18" init -q
CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" init >/dev/null 2>&1
rm -f "$TMP18/.git/hooks/post-commit"          # le hook saute : plus rien n'est journalise
echo x > "$TMP18/f.txt"; git -C "$TMP18" add f.txt
(cd "$TMP18" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q -m "un commit hors carnet")
CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" decide "pour que le journal existe" >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" doctor 2>&1 || true)
check "doctor signale le hook post-commit disparu" "!!  hook git post-commit" "$out"

# 30c. v1.7 — registre et vue d'ensemble de la flotte
check "init inscrit le depot au registre" "$TMP18" "$(cat "$PLANTRACK_REGISTRY")"
out=$(python3 "$PT" doctor --all 2>&1); rc=$?
check "doctor --all parcourt les depots enregistres" "$TMP18" "$out"
check "doctor --all compte les depots en defaut" "en defaut" "$out"
check_exit "doctor --all sort en erreur si un depot deraille" 1 "$rc"
echo "/tmp/depot-plantrack-inexistant" >> "$PLANTRACK_REGISTRY"
out=$(python3 "$PT" doctor --all 2>&1 || true)
check "doctor --all retire du registre un depot efface" "1 depot(s) efface(s) retire(s)" "$out"
check_not "et l entree ne revient pas" "depot-plantrack-inexistant" "$(cat "$PLANTRACK_REGISTRY")"
TMP20=$(mktemp -d); echo "$TMP20" >> "$PLANTRACK_REGISTRY"
out=$(python3 "$PT" doctor --all 2>&1 || true)
check "un depot present mais desinstalle est signale, pas efface" "installation absente" "$out"
rm -rf "$TMP20"
rm -rf "$TMP18"

# 30d. v1.7.1 — instantane de l'etat dans AGENTS.md, pour les agents sans hooks
TMP19=$(mktemp -d)
git -C "$TMP19" init -q
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" init >/dev/null 2>&1
check "init pose les marqueurs d etat dans AGENTS.md" "<!-- plantrack:state -->" "$(cat "$TMP19/AGENTS.md")"
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" decide "le carnet fait foi" >/dev/null 2>&1
echo x > "$TMP19/f.txt"; git -C "$TMP19" add f.txt
(cd "$TMP19" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q -m "feat: x")
out=$(cat "$TMP19/AGENTS.md")
check "le post-commit rafraichit l instantane, quel que soit l agent" "le carnet fait foi" "$out"
check "l instantane porte le fil ouvert d office" "travaux sur" "$out"
check_not "l instantane ne duplique pas les regles deja presentes au-dessus" "REGLES PLANTRACK" "$out"
n=$(grep -c "plantrack:state" "$TMP19/AGENTS.md")
check "un seul jeu de marqueurs d etat apres rafraichissement" "2" "$n"
check "injections.json est gitignore (propre a la machine)" "injections.json" "$(cat "$TMP19/.gitignore")"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" hook-context >/dev/null 2>&1; cat "$TMP19/.plantrack/injections.json")
check "hook-context laisse une trace horodatee de l injection" "claude" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" doctor 2>&1 || true)
check "doctor rend compte de l injection reelle" "etat injecte (claude le" "$out"
rm -rf "$TMP19"
# projet au repos : derniere injection vieille, seul le robot de la ronde a commite -> pas de panne
TMP19=$(mktemp -d); git -C "$TMP19" init -q
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" init >/dev/null 2>&1
printf '{"_depuis":"2020-01-01T00:00:00+00:00","claude":"2020-01-02T00:00:00+00:00"}' > "$TMP19/.plantrack/injections.json"
(cd "$TMP19" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q --allow-empty --no-verify -m "chore(plantrack): coeur mis a jour par la ronde")
out=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" doctor 2>&1 || true)
check "projet au repos (seul le robot a commite) : pas de panne d injection" "aucun travail depuis" "$out"
(cd "$TMP19" && env -u CLAUDE_PROJECT_DIR git -c user.name=t -c user.email=t@t commit -q --allow-empty --no-verify -m "feat: du vrai travail")
out=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" doctor 2>&1 || true)
check "du travail sans etat recu : la panne se voit" "!!  etat reellement injecte" "$out"
rm -rf "$TMP19"

# 30e. v1.7 — les regles sont injectees hors budget, jamais tronquees
out=$(ctx compact)
check "les regles sont reinjectees avec l etat" "REGLES PLANTRACK" "$out"
check "et portent la regle du verdict humain" "Tu ne valides jamais un bug toi-même" "$out"

# 31. un hook git occupe par un autre outil est GREFFE, jamais ecrase ni abandonne
# (renoncer laissait le garde-fou eteint pour de bon — cas de bcc sous lefthook)
TMP16=$(mktemp -d)
git -C "$TMP16" init -q
for h in post-commit pre-commit; do
  printf '#!/bin/sh\necho foreign-hook\nexit 0\n' > "$TMP16/.git/hooks/$h"
  chmod +x "$TMP16/.git/hooks/$h"
done
out=$(CLAUDE_PROJECT_DIR="$TMP16" python3 "$PT" init --git-hook 2>&1)
check "un hook etranger recoit la greffe PlanTrack" "greffe sur le hook existant" "$out"
check "le reste de l'installation continue malgre tout" "insere dans AGENTS.md" "$out"
post=$(cat "$TMP16/.git/hooks/post-commit")
check "le contenu etranger est preserve" "foreign-hook" "$post"
check "l appel PlanTrack est bien present" "hook-commit" "$post"
pre=$(cat "$TMP16/.git/hooks/pre-commit")
check "la greffe passe AVANT l exit de l occupant" \
  "pt.py precommit" "$(printf '%s' "$pre" | sed -n '1,4p')"
check "la greffe teste la presence de pt.py avant de bloquer" "[ -f .claude/hooks/pt.py ]" "$pre"
out=$(CLAUDE_PROJECT_DIR="$TMP16" python3 "$PT" init --git-hook 2>&1)
check "une seconde installation ne redouble pas la greffe" "deja en place" "$out"
check_exit "hook greffe toujours executable" 0 \
  "$(cd "$TMP16" && sh .git/hooks/post-commit >/dev/null 2>&1; echo $?)"
# une version ANTERIEURE de l'appel compte comme deja en place : sinon chaque
# mise a niveau empilerait une greffe de plus sur le meme hook
printf '#!/bin/sh\nexec python3 .claude/hooks/pt.py precommit\n' > "$TMP16/.git/hooks/pre-commit"
out=$(CLAUDE_PROJECT_DIR="$TMP16" python3 "$PT" init --git-hook 2>&1)
check "un appel PlanTrack d une version anterieure n est pas redouble" "deja en place" "$out"
rm -rf "$TMP16"

# 32. v1.6.0 — guides de test coches, caches derriere !testcheck (off par defaut)
TMP17=$(mktemp -d)
out=$(printf '{"prompt":"!guide un titre"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1); rc=$?
check_exit "!guide rejette le prompt (exit 2)" 2 "$rc"
check "!guide refuse tant que testcheck est off" "testcheck desactivee" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide "un titre" 2>&1)
check "plantrack guide refuse aussi tant que testcheck est off" "testcheck desactivee" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-context 2>&1)
check_not "rien dans le bloc reinjecte tant que testcheck est off" "Guide" "$out"

out=$(printf '{"prompt":"!testcheck on"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1); rc=$?
check_exit "!testcheck rejette le prompt (exit 2)" 2 "$rc"
check "!testcheck on active l'option" "testcheck active" "$out"

out=$(printf '{"prompt":"!guide parcours inscription"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1)
check "!guide cree g1 une fois testcheck actif" "guide g1 cree" "$out"
out=$(printf '{"prompt":"!step g1 cliquer sur inscription"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1)
check "!step ajoute s1 au guide" "etape s1 ajoutee" "$out"
CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" step g1 "verifier le mail de confirmation" >/dev/null 2>&1

out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-context 2>&1)
check "les etapes sans verdict ressortent dans le bloc" "etapes sans verdict" "$out"
check "s1 est nomme dans le bloc" "s1" "$out"

out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" check s1 ok 2>&1); rc=$?
check "check refuse cote agent (verdict reserve a l'humain)" "reserve a l'humain" "$out"
check_exit "check refuse cote agent sort en erreur" 1 "$rc"
out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" check s1 ko 2>&1)
check "check ko sans motif refuse" "motif obligatoire" "$out"
out=$(env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" check s1 ko -m "bouton introuvable" 2>&1)
check "check ko avec motif passe (humain)" "s1 : ko" "$out"
# d32 : point facon prolearn (geste + attendu), verdict relaye par telephone
CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" step g1 "ouvrir le menu" --attendu "trois onglets visibles" >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" check s3 ok --de "telephone : ouvrir le menu → ok" 2>&1)
check "check --de passe en env agent (verdict relaye)" "s3 : ok (canal : telephone" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide g1 2>&1)
check "le guide affiche le resultat attendu" "attendu : trois onglets visibles" "$out"
check "le guide affiche le motif d'un ko" "motif : bouton introuvable" "$out"

out=$(printf '{"prompt":"!check s2 ok"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1); rc=$?
check_exit "!check rejette le prompt (exit 2)" 2 "$rc"
check "!check ok verdict s2 cote hook" "s2 : ok" "$out"

out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-context 2>&1)
check_not "toutes les etapes verdictees : plus rien dans le bloc" "etapes sans verdict" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide g1 2>&1)
check "plantrack guide <id> affiche le verdict negatif" "✗ s1" "$out"
check "et le verdict positif" "✓ s2" "$out"

# guide-retirer : un guide remplace sort des listes SANS verdict, rien n'est efface
for i in 2 3 4 5 6 7 8; do
  CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide "guide numero $i" >/dev/null 2>&1
  CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" step g$i "geste $i" >/dev/null 2>&1
done
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-context 2>&1)
check "bloc : les 6 guides en attente les plus recents" "guide numero 8" "$out"
check_not "bloc : le plus ancien en attente cede la place" "guide numero 2:" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide-retirer g2 -m "remplace" 2>&1); rc=$?
check_exit "guide-retirer sans --de refuse" 1 "$rc"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide-retirer g8 --de "telephone : oui" 2>&1); rc=$?
check_exit "guide-retirer sans motif refuse" 1 "$rc"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide-retirer g8 -m "repris dans g9" --de "telephone : oui" 2>&1)
check "guide-retirer avec motif et --de passe" "g8 retire (canal : telephone" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide-retirer g8 -m "encore" --de "telephone : oui" 2>&1); rc=$?
check_exit "guide-retirer deux fois refuse" 1 "$rc"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-context 2>&1)
check_not "bloc : le guide retire n'apparait plus" "guide numero 8" "$out"
check "bloc : un guide plus ancien remonte a sa place" "guide numero 2:" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide g8 2>&1)
check "le guide retire reste consultable avec son motif" "retire le" "$out"
check "le guide retire garde son etape sans verdict" "· s" "$out"

out=$(printf '{"prompt":"!testcheck off"}' | CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" hook-prompt 2>&1)
check "!testcheck off desactive l'option" "testcheck desactive" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" guide g1 2>&1)
check "testcheck off : les donnees restent consultables (rien n'est efface)" "s1" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP17" python3 "$PT" step g1 "nouvelle etape" 2>&1)
check "testcheck off : creer une nouvelle etape est de nouveau refuse" "testcheck desactivee" "$out"
rm -rf "$TMP17"

# 18. d6 — plus aucune coupe : la fiche est ENTIERE (bugs, decisions, pieges,
# questions au complet), et le resume injecte en session ne porte que des
# compteurs et le renvoi vers la fiche — court par construction.
TMP18=$(mktemp -d)
L=$(python3 -c 'print("x"*130)')
for i in 1 2 3 4 5 6 7 8; do
  CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" bug "BUGCONSERVE$i $L" >/dev/null
done
for i in 5 6 7 8; do
  CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" bug b$i to_verify >/dev/null
done
for i in 1 2 3 4 5 6; do
  CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" decide "DECISIONCONSERVEE$i $L" >/dev/null
  CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" piege "PIEGECONSERVE$i $L" >/dev/null
  CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" question "QUESTIONCONSERVEE$i $(head -c 2000 /dev/urandom | tr -dc 'a-z ' | head -c ${#L})" >/dev/null  # textes distincts : un doublon serait refuse
done
blk=$(CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" status 2>&1)
for i in 1 8; do
  check "fiche : le bug b$i est entier" "BUGCONSERVE$i" "$blk"
done
check "fiche : les decisions actees au complet" "DECISIONCONSERVEE6" "$blk"
check "fiche : les pieges connus au complet" "PIEGECONSERVE6" "$blk"
check "fiche : les questions en attente au complet" "QUESTIONCONSERVEE6" "$blk"
check_not "fiche : plus jamais d elision" "elidee" "$blk"
# le resume injecte ne porte que des compteurs, et tient sous le plafond
r=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" hook-context 2>&1)
check_not "resume : pas de detail de bug" "BUGCONSERVE1" "$r"
check "resume : le compteur des bugs non corriges" "4 bug(s) non corrige(s)" "$r"
check "resume : le compteur des bugs a verdict" "4 bug(s) corrige(s) en attente de verdict humain" "$r"
check "resume : le renvoi vers la fiche est present" "instantane de l'etat" "$r"
n=$(printf '%s' "$r" | wc -c)
if [ "$n" -le 3000 ]; then echo "ok   - resume charge : toujours sous le plafond ($n chars)"
else echo "FAIL - resume charge : $n chars (> 3000)"; fail=1; fi
d=$(CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" doctor 2>&1)
check "doctor : le resume reste sous le budget" "ok  resume de session sous le budget" "$d"
# une section sans contenu ne doit pas annoncer son intitule dans le vide
TMP18b=$(mktemp -d)
vide=$(CLAUDE_PROJECT_DIR="$TMP18b" python3 "$PT" status 2>&1)
check_not "aucune tete de section vide dans un projet neuf" "Questions en attente" "$vide"
check_not "aucune tete de section vide dans un projet neuf (pieges)" "Pieges connus" "$vide"
rm -rf "$TMP18" "$TMP18b"

# 19. Le verdict humain sans quitter la session : !verify / !reject (humain par
# construction, comme !answer : seul l'humain tape un prompt) — audit du 13/09 :
# 0 verdict sur 48 bugs, la CLI exigeait un second terminal.
TMP19=$(mktemp -d)
P19() { CLAUDE_PROJECT_DIR="$TMP19" prompt "$1"; }
P19 '!focus verdicts' >/dev/null
P19 '!bug le bouton ne repond pas' >/dev/null
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" attempt b1 "le handler n est pas branche" >/dev/null 2>&1
out=$(P19 '!verify b1')
check "!verify refuse un bug qui n est pas to_verify" "to_verify" "$out"
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" bug b1 to_verify >/dev/null 2>&1
out=$(P19 '!reject b1'); check "!reject sans motif : usage" "usage" "$out"
out=$(P19 '!reject b1 le bouton reste mort'); rc=$?
check_exit "!reject rejette le prompt (exit 2)" 2 "$rc"
check "!reject rouvre le bug avec motif" "b1 rouvert avec motif" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" attempts b1 2>&1)
check "!reject : le motif est attache a la derniere tentative" "rejetee : le bouton reste mort" "$out"
CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" bug b1 to_verify >/dev/null 2>&1
out=$(P19 '!verify b1'); rc=$?
check_exit "!verify rejette le prompt (exit 2)" 2 "$rc"
check "!verify valide le bug" "b1 valide" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" status 2>&1)
check_not "bug valide : il quitte le bloc reinjecte" "b1" "$out"
out=$(P19 '!verify b9'); check "!verify sur id inconnu : erreur claire" "introuvable" "$out"
out=$(P19 '!help'); check "!help documente !verify et !reject" "!verify <id>" "$out"
# une question sans reponse depuis plus de 7 jours est un oubli au meme titre qu'un bug
printf '{"ts":"2026-01-01T00:00:00+00:00","kind":"question","id":"q1","text":"on garde le format ?"}\n' >> "$TMP19/.plantrack/events.jsonl"
d=$(CLAUDE_PROJECT_DIR="$TMP19" python3 "$PT" doctor 2>&1)
check "doctor : question sans reponse > 7 jours signalee" "!!  questions sans reponse (1 depuis plus de 7 jours)" "$d"
check "doctor : la question oubliee est nommee avec le geste" "!answer q1" "$d"
rm -rf "$TMP19"

# 20. Le parcours : une phase qui porte une REGLE, et une porte qui decide de la
# sortie. PlanTrack savait dire "phase 2 en cours", pas "en phase 2 tu livres des
# pistes avant toute question" (note bcc du 13/09, q14/d95).
TMP20=$(mktemp -d)
A20() { CLAUDE_PROJECT_DIR="$TMP20" python3 "$PT" "$@" 2>&1; }
H20() { CLAUDE_PROJECT_DIR="$TMP20" H "$@"; }
P20() { CLAUDE_PROJECT_DIR="$TMP20" prompt "$1"; }
PARC="$(cd "$(dirname "$PT")/../.." && pwd)/parcours/projet-client.json"

out=$(A20 parcours import "$PARC")
check "parcours import est reserve a l humain" "reserve a l'humain" "$out"
out=$(echo y | H20 parcours import "$PARC")
check "parcours import ecrit apres confirmation" "parcours projet-client enregistre" "$out"

# une regle plus longue que le budget de ligne est refusee A L IMPORT : injectee,
# elle ferait elider le reste de l'etat sans que personne ne le voie
LONGUE="$TMP20/longue.json"
python3 - "$LONGUE" <<'PY'
import json, sys
json.dump({"nom": "trop-long", "phases": [{"nom": "p", "regle": "x" * 200}]},
          open(sys.argv[1], "w", encoding="utf-8"))
PY
out=$(echo y | H20 parcours import "$LONGUE")
check "une regle-paragraphe est refusee a l import" "maximum 140" "$out"
SANSREGLE="$TMP20/sansregle.json"
python3 - "$SANSREGLE" <<'PY'
import json, sys
json.dump({"nom": "creux", "phases": [{"nom": "p"}]}, open(sys.argv[1], "w", encoding="utf-8"))
PY
out=$(echo y | H20 parcours import "$SANSREGLE")
check "une phase sans regle est refusee a l import" "regle" "$out"

out=$(A20 parcours start projet-client)
check "parcours start ouvre la phase 1" "phase 1/5" "$out"
out=$(A20 parcours start projet-client)
check "un parcours deja lance ne se relance pas" "tourne deja" "$out"

# la regle sort en TETE du bloc et au rang 0 : une consigne elidee n'existe pas
out=$(CLAUDE_PROJECT_DIR="$TMP20" ctx startup)
check "la phase active est injectee dans le bloc" "PARCOURS projet-client — phase 1/5" "$out"
check "la regle de la phase est injectee" "Au plus trois questions" "$out"
check "la porte est annoncee a l agent" "porte agent" "$out"

out=$(A20 phase next)
check "porte agent : l agent passe seul" "phase 2/5" "$out"
out=$(A20 phase next)
check "porte humaine sans question : refus" "aucune question n'a ete posee" "$out"
A20 question "laquelle des trois ?" >/dev/null
out=$(A20 phase next)
check "porte humaine, question sans reponse : refus" "attend(ent) toujours une reponse" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP20" ctx startup)
check "porte humaine : le bloc l annonce" "porte humaine" "$out"
H20 answer q1 "la deuxieme" >/dev/null
out=$(A20 phase next)
check "porte humaine : la reponse ouvre la porte" "phase 3/5" "$out"

# une question posee dans une phase qui n'en veut pas : avertissement, pas blocage
A20 question "on valide ?" >/dev/null; H20 answer q2 "oui" >/dev/null
A20 phase next >/dev/null
out=$(A20 question "je fais quoi pour la couleur ?")
check "question dans une phase sans question : avertie sur le champ" "seul l'humain peut faire" "$out"
out=$(A20 doctor)
check_not "d59 : une question de prerequis humain n est plus un defaut" "hors porte" "$out"
check_not "doctor n interdit rien, il avertit" "refuse" "$out"

# fin de parcours : pas de phase 6 inventee
A20 phase next >/dev/null
A20 question "verdict ?" >/dev/null; H20 answer q4 "ok" >/dev/null
out=$(A20 phase next)
check "la derniere phase acheve le parcours" "parcours projet-client acheve" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP20" ctx startup)
check_not "parcours acheve : plus de regle injectee" "PARCOURS projet-client" "$out"

# ce que bcc lit pour son ecran de completude
A20 parcours start projet-client >/dev/null 2>&1
out=$(A20 parcours json)
check "parcours json : la phase courante" '"parcours": null' "$out"
out=$(A20 phase next)
check "phase next sans phase active : message clair" "aucune phase active" "$out"

# une phase creee a la main n'appartient a aucun parcours : phase done reste le chemin
TMP20b=$(mktemp -d)
CLAUDE_PROJECT_DIR="$TMP20b" python3 "$PT" phase add "au fil de l eau" >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP20b" python3 "$PT" phase start p1 >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP20b" python3 "$PT" phase next 2>&1)
check "phase hors parcours : next renvoie vers phase done" "n'appartient a aucun parcours" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP20b" ctx startup)
check_not "une phase sans regle n encombre pas le bloc" "regle :" "$out"
rm -rf "$TMP20" "$TMP20b"

# 21. b10 — la fenetre d'usage se prend sur l'horloge de GIT, pas sur celle du
# journal. Le hook post-commit tourne APRES le commit : qu'il franchisse une
# seconde et `git log --since` excluait le premier commit que le journal, lui,
# comptait — l'ecart annoncait 2/1 sans qu'un seul commit manque. C'etait le
# test 30 rouge par intermittence (pg8). Ici la course est FORCEE, plus subie :
# le ts du journal est pose une seconde apres la date du commit.
TMP21=$(mktemp -d)
(cd "$TMP21" && git init -q . && git config user.email t@t && git config user.name t \
  && mkdir -p .plantrack .git/hooks && echo hook-commit > .git/hooks/post-commit \
  && echo a > f && git add f && git commit -q -m one) >/dev/null 2>&1
SHA=$(cd "$TMP21" && git log -1 --format=%H)
CD=$(cd "$TMP21" && git log -1 --format=%cI)
TS=$(python3 -c "
from datetime import datetime, timedelta, timezone
print((datetime.fromisoformat('$CD') + timedelta(seconds=1)).astimezone(timezone.utc).isoformat(timespec='seconds'))")
printf '{"ts":"%s","kind":"commit","id":"c1","sha":"%s","thread":"t1"}\n' "$TS" "$SHA" \
  > "$TMP21/.plantrack/events.jsonl"
out=$(CLAUDE_PROJECT_DIR="$TMP21" python3 "$PT" doctor 2>&1)
check "hook une seconde apres le commit : le commit reste dans la fenetre" \
  "commits arrives au carnet (1/1" "$out"
# sha introuvable (commit amende ou reset, pg4) : repli sur le ts du journal,
# jamais une exception qui emporterait tout le doctor
printf '{"ts":"%s","kind":"commit","id":"c2","sha":"0000000","thread":"t1"}\n' "$TS" \
  >> "$TMP21/.plantrack/events.jsonl"
out=$(CLAUDE_PROJECT_DIR="$TMP21" python3 "$PT" doctor 2>&1)
check "un sha introuvable ne casse pas le controle d usage" "commits arrives au carnet" "$out"
# un journal venu d'un pull est une entree non fiable : un « sha » en forme
# d'option (--output=...) ferait ecrire git n'importe ou
printf '{"ts":"2000-01-01T00:00:00+00:00","kind":"commit","id":"c0","sha":"--output=%s","thread":"t1"}\n' \
  "$TMP21/pirate" >> "$TMP21/.plantrack/events.jsonl"
CLAUDE_PROJECT_DIR="$TMP21" python3 "$PT" doctor >/dev/null 2>&1
check "un sha en forme d option n est jamais passe a git" absent \
  "$([ -e "$TMP21/pirate" ] && echo ecrit || echo absent)"
rm -rf "$TMP21"

# 22. b5 — worktree git : `.git` est un FICHIER 'gitdir: <chemin>', pas un
# repertoire. Sans resolution, branch() lit un HEAD absent et retombe en silence
# sur 'le depot', et l'installation refuse 'pas de depot git ici'. Les hooks, eux,
# vivent dans le repertoire COMMUN du depot principal, jamais dans le worktree.
TMP22=$(mktemp -d)
(cd "$TMP22" && git init -q principal && cd principal && git config user.email t@t \
  && git config user.name t && git commit -q --allow-empty -m init \
  && git worktree add -q ../feature -b feature) >/dev/null 2>&1
WT="$TMP22/feature"
out=$(CLAUDE_PROJECT_DIR="$WT" python3 "$PT" init --git-hook 2>&1)
check "worktree : l installation ne refuse plus le depot" "installation terminee" "$out"
check "worktree : le garde-fou pre-commit est pose" "hook pre-commit installe" "$out"
check "worktree : les hooks vont au repertoire commun" ok \
  "$([ -f "$TMP22/principal/.git/hooks/post-commit" ] && echo ok || echo absent)"
check "worktree : rien n a ete ecrit dans le repertoire du worktree" ok \
  "$([ -d "$TMP22/principal/.git/worktrees/feature/hooks" ] && echo dedans || echo ok)"
(cd "$WT" && export CLAUDE_PROJECT_DIR="$WT" && echo x > f.txt && git add f.txt \
  && git commit -q --no-verify -m "essai") >/dev/null 2>&1
# le sha, pas le ratio du doctor : le commit d'amorce du depot principal tombe
# dans la meme seconde et fausserait le compte (meme famille que pg8)
SHA22=$(cd "$WT" && git log -1 --format=%h)
check "worktree : le commit arrive au carnet" "$SHA22" "$(cat "$WT/.plantrack/events.jsonl")"
out=$(CLAUDE_PROJECT_DIR="$WT" python3 -c "
import importlib.util, sys
s = importlib.util.spec_from_file_location('pt', sys.argv[1])
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(m.branch())" "$PT" 2>&1)
check "worktree : la branche est lue, pas devinee" feature "$out"
rm -rf "$TMP22"

# 23. b11 — "plantrack bug verify b5" : mots inverses. La desambiguation ne
# regardait que le premier argument, donc la commande partait en TEXTE et creait
# un bug fantome dans un journal qui ne s'efface pas. Refus + bonne forme.
TMP23=$(mktemp -d)
(cd "$TMP23" && git init -q .) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP23" python3 "$PT" init >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP23" python3 "$PT" bug "un vrai bug" >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP23" python3 "$PT" bug verify b1 2>&1)
check "mots inverses : la commande est refusee" "mots inverses" "$out"
check "et la bonne forme est rappelee" "plantrack bug b1 verify" "$out"
check_not "aucun bug fantome n a ete cree" "b2 enregistre" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP23" python3 "$PT" bug "regression sur b1" 2>&1)
check "un texte libre qui cite un id reste un bug" "b2 enregistre" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP23" python3 "$PT" bug b1 to_verify 2>&1)
check "la forme correcte passe toujours" "b1 -> to_verify" "$out"
rm -rf "$TMP23"

# 24. b4/d6 — la note pedagogique du fil auto-ouvert reste affichee sous le fil,
# et plus rien ne s'elide : les bugs restent entiers dans la fiche a cote d'elle.
TMP24=$(mktemp -d)
(cd "$TMP24" && git init -q . && git config user.email t@t && git config user.name t) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP24" python3 "$PT" init >/dev/null 2>&1
(cd "$TMP24" && export CLAUDE_PROJECT_DIR="$TMP24" && echo a > f \
  && git add f && git commit -q --no-verify -m un) >/dev/null 2>&1
L24=$(python3 -c 'print("y"*130)')
for i in 1 2 3 4 5 6; do
  CLAUDE_PROJECT_DIR="$TMP24" python3 "$PT" bug "BUGVIVANT$i $L24" >/dev/null
done
blk=$(CLAUDE_PROJECT_DIR="$TMP24" python3 "$PT" status 2>&1)
check "fil auto-ouvert : la note reste affichee a taille normale" "fil ouvert d'office" "$blk"
check "les bugs non corriges restent entiers a cote de la note" "BUGVIVANT6" "$blk"
rm -rf "$TMP24"

# 25. b7 — un hook ne doit jamais bloquer une session, donc il avale ses pannes.
# Avalees SANS TRACE, elles sont invisibles, meme pour le doctor (contre d2).
# Ici la panne est reelle : injections.json illisible fait echouer note_injection
# a chaque demarrage. Le hook continue de servir l'etat, mais il le dit.
TMP25=$(mktemp -d)
(cd "$TMP25" && git init -q .) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" init >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" bug "un bug quelconque" >/dev/null
check "incidents.log est gitignore" ".plantrack/incidents.log" "$(cat "$TMP25/.gitignore")"
out=$(CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" doctor 2>&1)
check "aucune panne avalee au depart" "ok  pannes avalees par les hooks (0" "$out"
printf 'pas du json' > "$TMP25/.plantrack/injections.json"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" hook-context 2>&1)
check "la panne n empeche pas le hook de servir l etat" "1 bug(s) non corrige(s)" "$out"
check "la panne est tracee, avec son origine" "note_injection" "$(cat "$TMP25/.plantrack/incidents.log")"
out=$(CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" doctor 2>&1)
check "le doctor annonce la panne avalee" "!!  pannes avalees par les hooks (1" "$out"
check "et donne la derniere trace" "JSONDecodeError" "$out"
# Le voyant s'eteint seul : la panne d'avant le correctif est traitee, gardee.
sleep 1
CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" bug b1 to_verify >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" doctor 2>&1)
check "apres correctif, la panne passee ne rougit plus" "ok  pannes avalees par les hooks (0" "$out"
check "et elle reste annoncee comme traitee" "traitee(s) par b1" "$out"
check "sans effacer la trace" "note_injection" "$(cat "$TMP25/.plantrack/incidents.log")"
sleep 1
printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" hook-context >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" doctor 2>&1)
check "si elle revient apres le correctif, le voyant se rallume" "!!  pannes avalees par les hooks (1" "$out"
# une panne du coeur se corrige dans le depot PlanTrack : c'est la mise a jour qui l'apporte
sleep 1
python3 - "$TMP25/.plantrack/injections.json" <<'E'
import json, sys, datetime
p = sys.argv[1]; d = {}  # le fichier a ete corrompu plus haut pour provoquer la panne
d["_coeur"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
json.dump(d, open(p, "w"))
E
out=$(CLAUDE_PROJECT_DIR="$TMP25" python3 "$PT" doctor 2>&1)
check "la mise a jour du coeur eteint les pannes d avant" "traitee(s) par la mise a jour du coeur" "$out"
check "et le voyant repasse au vert" "ok  pannes avalees par les hooks (0" "$out"
rm -rf "$TMP25"

# 26. b6 — hook-filelog n'ecoutait que Edit|Write|MultiEdit|NotebookEdit : une
# ecriture via Bash (sed -i, redirection, heredoc) n'etait jamais journalisee.
# Le hook extrait desormais les cibles d'ecriture de la commande — best effort :
# seul un chemin qui existe vraiment apres la commande est retenu.
TMP26=$(mktemp -d)
(cd "$TMP26" && git init -q .) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP26" python3 "$PT" init >/dev/null 2>&1
printf '{"prompt":"!focus fil bash"}' | CLAUDE_PROJECT_DIR="$TMP26" python3 "$PT" hook-prompt >/dev/null 2>&1
mkdir -p "$TMP26/src"
echo v1 > "$TMP26/src/conf.txt"; echo v1 > "$TMP26/src/log.txt"; echo v1 > "$TMP26/src/notes.md"
flog() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"},"cwd":"%s"}' "$1" "$TMP26" | CLAUDE_PROJECT_DIR="$TMP26" python3 "$PT" hook-filelog; }
flog "sed -i s/v1/v2/ src/conf.txt"
check "b6 : sed -i journalise sa cible" '"text": "src/conf.txt"' "$(cat "$TMP26/.plantrack/events.jsonl")"
flog "echo ligne >> src/log.txt 2>/dev/null"
check "b6 : la redirection >> est journalisee" '"text": "src/log.txt"' "$(cat "$TMP26/.plantrack/events.jsonl")"
check_not "b6 : /dev/null n est pas un fichier touche" '"text": "/dev/null"' "$(cat "$TMP26/.plantrack/events.jsonl")"
flog "cat > src/notes.md <<EOF"
check "b6 : le heredoc journalise sa cible" '"text": "src/notes.md"' "$(cat "$TMP26/.plantrack/events.jsonl")"
flog "grep -n motif src/conf.txt > /tmp/inexistant-b6-xyz.txt"
check_not "b6 : une cible qui n existe pas n est pas journalisee" "inexistant-b6-xyz" "$(cat "$TMP26/.plantrack/events.jsonl")"
n=$(grep -c '"text": "src/conf.txt"' "$TMP26/.plantrack/events.jsonl")
check "b6 : une lecture pure ne journalise pas son argument" "1" "$n"
# le matcher d'une installation existante doit etre rafraichi par init (la
# fusion comparait sur la commande seule : l'entree etait 'deja en place')
python3 - "$TMP26/.claude/settings.json" <<'EOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["hooks"]["PostToolUse"][0]["matcher"] = "Edit|Write|MultiEdit|NotebookEdit"
json.dump(d, open(p, "w"), indent=2)
EOF
CLAUDE_PROJECT_DIR="$TMP26" python3 "$PT" init >/dev/null 2>&1
check "b6 : init rafraichit un matcher perime" "Edit|Write|MultiEdit|NotebookEdit|Bash" "$(cat "$TMP26/.claude/settings.json")"
rm -rf "$TMP26"

# 27. b9 — l'instantane AGENTS.md n'etait regenere qu'au post-commit : une
# ecriture sans commit derriere (decision, bug_status, question) laissait le
# fichier perime pour tout agent qui le LIT (Codex, Gemini, relecture humaine).
# Desormais tout processus qui ecrit au journal rafraichit l'instantane en sortant.
TMP27=$(mktemp -d)
(cd "$TMP27" && git init -q .) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP27" python3 "$PT" init >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP27" python3 "$PT" decide "le cache passe sur redis, sans commit" >/dev/null
check "b9 : une decision CLI sans commit rafraichit AGENTS.md" "le cache passe sur redis" "$(cat "$TMP27/AGENTS.md")"
printf '{"prompt":"!bug la pagination saute une page"}' | CLAUDE_PROJECT_DIR="$TMP27" python3 "$PT" hook-prompt >/dev/null 2>&1
check "b9 : un !bug via hook (exit 2) rafraichit AGENTS.md" "la pagination saute une page" "$(cat "$TMP27/AGENTS.md")"
CLAUDE_PROJECT_DIR="$TMP27" python3 "$PT" attempt b1 "hypothese posee" >/dev/null
CLAUDE_PROJECT_DIR="$TMP27" python3 "$PT" bug b1 to_verify >/dev/null
check "b9 : un changement de statut sans commit suit dans AGENTS.md" "b1 (to_verify)" "$(cat "$TMP27/AGENTS.md")"
rm -rf "$TMP27"

# --- 31. canal humain relaye (--de, d107) : verify/reject/answer attestes ---
echo; echo "-- canal humain relaye (--de) --"
TMP31=$(mktemp -d)
(cd "$TMP31" && git init -q .) >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" init >/dev/null 2>&1
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" bug "le tri saute une ligne" >/dev/null
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" attempt b1 "corrige l'index de depart" >/dev/null
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" bug b1 to_verify >/dev/null
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" verify b1 2>&1) && ec=0 || ec=$?
check "d107 : verify sans --de reste bloque en env agent" "reserve a l'humain" "$out"
check "d107 : le refus enseigne la forme relayee" '--de' "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" verify b1 --de "tel 23/09 : carte 'b1 ton verdict ?' -> Valider" 2>&1)
check "d107 : verify --de atteste passe en env agent" "b1 valide" "$out"
check "d107 : le canal est journalise avec le verdict" '"canal": "tel 23/09' "$(cat "$TMP31/.plantrack/events.jsonl")"
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" bug "le filtre perd la casse" >/dev/null
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" attempt b2 "normalise en minuscules" >/dev/null
CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" bug b2 to_verify >/dev/null
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" reject b2 --de "carnet web 23/09 : coche Refuser" -m "la casse revient sur les accents" 2>&1)
check "d107 : reject --de atteste rouvre le bug" "b2 rouvert avec motif" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" question "faut-il paginer la liste ?" 2>&1)
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" answer q1 oui, par 20 --de "tel 23/09 : carte pagination -> oui par 20" 2>&1)
check "d107 : answer --de atteste enregistre la reponse" "q1 repondue" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" verify b1 --de 2>&1) && ec=0 || ec=$?
check "d107 : --de sans attestation refuse" "attend l'attestation" "$out"
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" plan import /dev/null 2>&1) && ec=0 || ec=$?
check "d107 : les autres gestes humains restent verrouilles" "reserve a l'humain" "$out"
# b12 : la fiche complete n'a AUCUN plafond de nombre — un 9e/10e bug reste visible
for i in $(seq 1 10); do CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" bug "defaut numero special$i" >/dev/null; done
out=$(CLAUDE_PROJECT_DIR="$TMP31" python3 "$PT" status)
check "b12 : le 1er des 10 bugs reste dans la fiche" "special1" "$out"
check "b12 : le 10e aussi" "special10" "$out"
rm -rf "$TMP31"

# b14 : un commit fait dans une copie git worktree arrive dans le carnet du depot principal
W=$(mktemp -d); git -C "$W" init -q m && cd "$W/m" && git commit -q --allow-empty -m init
mkdir .plantrack && : > .plantrack/events.jsonl && git worktree add -q "$W/copie" 2>/dev/null; cd - >/dev/null
: > "$W/m/AGENTS.md"; : > "$W/copie/AGENTS.md"
CLAUDE_PROJECT_DIR="$W/copie" python3 "$PT" decide "prise dans la copie" >/dev/null 2>&1
check "b14 : decision d'une copie dans le carnet principal" "prise dans la copie" "$(cat "$W/m/.plantrack/events.jsonl")"
check "worktree : la fiche de la copie suit" "prise dans la copie" "$(cat "$W/copie/AGENTS.md")"
check "worktree : celle du principal aussi" "prise dans la copie" "$(cat "$W/m/AGENTS.md")"
CLAUDE_PROJECT_DIR="$W/m" python3 "$PT" decide "prise dans le principal" >/dev/null 2>&1
check "worktree : une ecriture du principal met la copie a jour" "prise dans le principal" "$(cat "$W/copie/AGENTS.md")"
rm -rf "$W"

# Ronde dans chaque projet (d51) : le coeur est rattrape et commite seul, sans embarquer
# le travail en cours ; pt.py retouche a la main -> pas touche. uvx simule par un faux.
R=$(mktemp -d); mkdir "$R/bin"
printf '#!/bin/sh\necho "$@" > "%s/args"\nwhile [ "$1" != plantrack@latest ]; do shift; done; shift; exec python3 "%s" "$@"\n' "$R" "$PT" > "$R/bin/uvx"; chmod +x "$R/bin/uvx"
r() { (cd "$D" && PATH="$R/bin:$PATH" CLAUDE_PROJECT_DIR="$D" python3 "$PT" ronde); }
D="$R/depot"; git init -q "$D" && CLAUDE_PROJECT_DIR="$D" python3 "$PT" init >/dev/null 2>&1
git -C "$D" add -A && git -C "$D" commit -qm init
echo "# ancienne version" >> "$D/.claude/hooks/pt.py" && git -C "$D" commit -qam vieux
echo travail > "$D/en-cours.txt"
out=$(r); check "ronde : coeur rattrape" "OK" "$(cmp -s "$D/.claude/hooks/pt.py" "$PT" && echo OK)"
check "ronde : commit du rattrapage" "par la ronde" "$(git -C "$D" log -1 --format=%s)"
# b24 : uvx ne doit jamais rejouer une vieille version en cache (v1.9.28 servie le 28/10 19h25)
check "ronde : uvx rafraichit plantrack" "--refresh-package plantrack plantrack@latest" "$(cat "$R/args")"
check "ronde : travail en cours non embarque" "?? en-cours.txt" "$(git -C "$D" status --porcelain)"
check "ronde : deja a jour" "deja a jour" "$(r)"
echo "# retouche" >> "$D/.claude/hooks/pt.py"; cp "$D/.claude/hooks/pt.py" "$R/main"
r >/dev/null
check "ronde : pt.py retouche a la main pas touche" "OK" "$(cmp -s "$D/.claude/hooks/pt.py" "$R/main" && echo OK)"
git -C "$D" checkout -q -- .claude/hooks/pt.py
# b20 : pt.py suivi, modifie mais identique a une version publiee (vieille mise a jour
# jamais commitee) -> rattrape et commite
git -C "$(dirname "$PT")" show v1.9.12:.claude/hooks/pt.py > "$D/.claude/hooks/pt.py"
out=$(r)
check_not "b20 : update --si-publie va au bout (init sans --si-publie)" "usage" "$out"
check "b20 : version publiee non commitee rattrapee" "OK" "$(cmp -s "$D/.claude/hooks/pt.py" "$PT" && echo OK)"
check "b20 : et commitee" "propre" "$(git -C "$D" status --porcelain .claude/hooks/pt.py | grep -q . || echo propre)"
# .claude jamais commite (Myview) : le pt.py non suivi n'est pas « retouche », il se met a jour
D2="$R/libre"; git init -q "$D2" && CLAUDE_PROJECT_DIR="$D2" python3 "$PT" init >/dev/null 2>&1
git -C "$D2" commit -q --allow-empty -m init; echo "# ancienne version" >> "$D2/.claude/hooks/pt.py"
(cd "$D2" && PATH="$R/bin:$PATH" CLAUDE_PROJECT_DIR="$D2" python3 "$PT" ronde >/dev/null)
check "ronde : pt.py jamais commite mis a jour" "OK" "$(cmp -s "$D2/.claude/hooks/pt.py" "$PT" && echo OK)"
# a l'ouverture : une ronde au plus toutes les 4 h, jamais dans un bac a sable (/tmp)
echo '{}' | CLAUDE_PROJECT_DIR="$D" python3 "$PT" hook-context >/dev/null 2>&1
check_not "ronde : pas de ronde dans /tmp" "lancee" "$(cat "$D/.plantrack/ronde.log" 2>/dev/null)"
for i in 1 2; do echo '{}' | TMPDIR="$R/bin" PATH="$R/bin:$PATH" CLAUDE_PROJECT_DIR="$D" python3 "$PT" hook-context >/dev/null 2>&1; done
check "ronde : lancee a l'ouverture, une seule fois en 4 h" "1" "$(grep -c lancee "$D/.plantrack/ronde.log")"
sleep 1

# d316 : `./plantrack update` dans un projet = il se met a jour lui-meme, depuis le DERNIER
# TAG du depot source local (jamais son travail en cours), Checker compris, commit fait
S="$R/source"; mkdir -p "$S/.claude"; cp -r "$(dirname "$PT")" "$S/.claude/hooks"
printf '[project]\nname = "plantrack"\n' > "$S/pyproject.toml"
git -C "$S" init -q && git -C "$S" add -A && git -C "$S" -c user.name=t -c user.email=t@t commit -qm src && git -C "$S" tag v9.9.9
echo "# travail en cours de la source" >> "$S/.claude/hooks/pt.py"
P="$R/projet"; git init -q "$P" && CLAUDE_PROJECT_DIR="$P" python3 "$PT" init >/dev/null 2>&1
git -C "$P" add -A && git -C "$P" commit -qm init
echo "# ancienne version" >> "$P/.claude/hooks/pt.py" && git -C "$P" commit -qam vieux
echo travail > "$P/en-cours.txt"
U() { (cd "$P" && PLANTRACK_SOURCE="$1" PATH="$R/bin:$PATH" CLAUDE_PROJECT_DIR="$P" python3 "$P/.claude/hooks/pt.py" update 2>&1); }
out=$(U "$S")
check "update : annonce la version" "mis a jour vers v9.9.9" "$out"
check "update : pt.py du tag installe" "OK" "$(git -C "$S" show v9.9.9:.claude/hooks/pt.py | cmp -s - "$P/.claude/hooks/pt.py" && echo OK)"
check_not "update : jamais le travail en cours de la source" "travail en cours de la source" "$(cat "$P/.claude/hooks/pt.py")"
check "update : commit fait" "mise a jour vers v9.9.9" "$(git -C "$P" log -1 --format=%s)"
check "update : travail du projet non embarque" "?? en-cours.txt" "$(git -C "$P" status --porcelain)"
check "update : deja a jour" "deja a jour (v9.9.9)" "$(U "$S")"
echo "# ancienne version" >> "$P/.claude/hooks/pt.py" && git -C "$P" commit -qam vieux2
check "update : sans source locale, repli PyPI" "--refresh-package plantrack plantrack@latest update" "$(U "$R/absente" >/dev/null; cat "$R/args")"
check "update : dans le depot source, rien" "depot source" "$(cd "$S" && CLAUDE_PROJECT_DIR="$S" python3 "$S/.claude/hooks/pt.py" update 2>&1)"

# Bilan de la semaine (d37) : des nombres seulement, un depot calme se tait
B() { CLAUDE_PROJECT_DIR="$D" python3 "$PT" "$@" 2>/dev/null; }
: > "$R/vide"
# pg31 : sans PLANTRACK_ORCHESTRE, le test lisait le journal du vrai chef d'orchestre du serveur
check "bilan --all : rien a dire, rien d'ecrit" "VIDE" "$(PLANTRACK_REGISTRY="$R/vide" PLANTRACK_ORCHESTRE="$R/sans-orchestre" python3 "$PT" bilan --all | grep -q . || echo VIDE)"
# b54 : la banniere de demarrage d'earlyoom n'est pas un programme tue
mkdir -p "$R/orch54" "$R/bin54"; : > "$R/orch54/journal.log"
printf '%s\n' '#!/bin/sh' 'echo "nov 17 earlyoom[1]: sending SIGTERM when mem <=  5.00% and swap <= 100.00%,"' 'echo "nov 17 earlyoom[1]: sending SIGTERM to process 42 uid 0 \"chrome\": badness 900, VmRSS 300 MiB"' > "$R/bin54/journalctl"; chmod +x "$R/bin54/journalctl"
check "bilan --all : la banniere d'earlyoom n'est pas comptee (b54)" "a du tuer 1 programme(s)" \
  "$(PATH="$R/bin54:$PATH" PLANTRACK_REGISTRY="$R/vide" PLANTRACK_ORCHESTRE="$R/orch54" python3 "$PT" bilan --all)"
B decide "une decision" >/dev/null; B question "texte secret de la question" >/dev/null
out=$(B bilan)
check "bilan : ce qui a avance" "1 décision" "$out"
check "bilan : ce qui attend l'humain" "attend ton avis : 1 question" "$out"
check_not "bilan : jamais le texte d'une question" "texte secret" "$out"
echo "$D" > "$R/reg"
out=$(PLANTRACK_REGISTRY="$R/reg" python3 "$PT" bilan --all)
check "bilan --all : une ligne par depot" "• depot : 1 commit, 1 décision" "$out"
check_not "bilan : depot sain sans alerte" "en panne" "$out"
# b55 : une copie de travail inscrite au registre ne sort pas une seconde fois (depot a part)
D5="$R/d55"; git init -q "$D5" && CLAUDE_PROJECT_DIR="$D5" python3 "$PT" init >/dev/null 2>&1
git -C "$D5" add -A && git -C "$D5" commit -qm init
CLAUDE_PROJECT_DIR="$D5" python3 "$PT" decide "une decision" >/dev/null 2>&1
git -C "$D5" worktree add -q "$R/copie55" 2>/dev/null
printf '%s\n%s\n' "$R/copie55" "$D5" > "$R/reg55"
B55() { PATH="$R/bin:$PATH" PLANTRACK_REGISTRY="$R/reg55" PLANTRACK_ORCHESTRE="$R/sans-orchestre" python3 "$PT" "$@" 2>/dev/null; }
check "bilan --all : une copie de travail ne sort pas en double (b55)" "1" "$(B55 bilan --all | grep -c '^•')"
check "bilan --all : sous le nom du depot principal (b55)" "d55 : 1 décision" "$(B55 bilan --all)"
check "doctor --all : une copie de travail comptee une fois (b55)" "1 depot(s)" "$(B55 doctor --all)"
# bilan --rattraper : un depot en retard jamais rouvert fait sa ronde le dimanche
git -C "$D5" worktree remove --force "$R/copie55"; echo "$D5" > "$R/reg55"
echo "# vieux coeur" >> "$D5/.claude/hooks/pt.py"; git -C "$D5" commit -qam "vieux coeur"
out=$(B55 bilan --all --rattraper)
check "bilan --rattraper : coeur en retard remis a niveau" "OK" "$(cmp -s "$D5/.claude/hooks/pt.py" "$PT" && echo OK)"
check "bilan --rattraper : dit qui a ete remis a jour" "Remis à jour tout seuls (pas ouverts depuis longtemps) : d55" "$out"
check_not "bilan --rattraper : depot a jour pas relance" "Remis à jour" "$(B55 bilan --all --rattraper)"
touch -d '10 days ago' "$D/.plantrack/ronde.log" "$D/.plantrack/events.jsonl"
check "bilan : depot oublie signale" "pas ouvert depuis 10 jours" "$(B bilan)"
echo '{"ts": "2026-01-01T00:00:00+00:00", "kind": "question", "id": "q99", "text": "vieille question"}' >> "$D/.plantrack/events.jsonl"
B piege "regenere la fiche" >/dev/null
out=$(B bilan --jours 30)
check_not "bilan : une attente n'est pas une panne" "en panne" "$out"
check "bilan : l'attente reste dite" "attend ton avis : 2 questions" "$out"
sed -i 's/hook-precompact//' "$D/.claude/settings.json"
check "bilan : depot en panne en tete" "⚠ en panne (1 défaut) — depot" "$(B bilan --jours 30)"
out=$(BILAN_CMD="echo coucou" BILAN_ENVOI=echo bash "$(dirname "$0")/../bilan.sh")
check "bilan.sh : envoie le bilan" "coucou" "$out"
out=$(BILAN_CMD=true BILAN_ENVOI="echo ENVOYE" bash "$(dirname "$0")/../bilan.sh")
check_not "bilan.sh : rien a dire, rien d'envoye" "ENVOYE" "$out"

# Releve de sante quotidien (d57) : une ligne par depot, bulle sur panne NEUVE seulement
RV() { PLANTRACK_REGISTRY="$R/reg" python3 "$PT" releve "$@" 2>/dev/null; }
out=$(RV)
check "releve : panne neuve signalee" "nouvelle panne :" "$out"
check "releve : une ligne par depot" "1" "$(grep -c '"depot"' "$TMP/.plantrack/sante.jsonl")"
check_exit "releve : panne qui dure, rien de neuf" "" "$(RV)"
check "bilan --all : tendance de sante" "Santé : 0 jour vert sur 1 — souci : depot (1 j)" \
  "$(PLANTRACK_REGISTRY="$R/reg" python3 "$PT" bilan --all)"
python3 - "$TMP/.plantrack/sante.jsonl" <<'PY'
import sys; open(sys.argv[1], "a").write('{"jour": "2026-01-01", "depot": "/x/vert", "ko": []}\n')
PY
out=$(RV --rapport)
check "releve --rapport : periode et pannes" "(2026-01-01 →" "$out"
check "releve --rapport : detail par projet" "• depot : hook hook-precompact" "$out"
out=$(RELEVE_CMD="echo panne" RELEVE_ENVOI=echo RELEVE_FIN=2999-01-01 bash "$(dirname "$0")/../releve.sh")
check "releve.sh : bulle sur panne neuve" "panne --ton probleme" "$out"
out=$(RELEVE_CMD="echo" RELEVE_ENVOI=echo RELEVE_FIN=2000-01-01 RELEVE_ARRET="echo ARRET" bash "$(dirname "$0")/../releve.sh")
check "releve.sh : fin -> rapport puis arret du minuteur" "ARRET" "$out"
rm -rf "$R"

# pg3 (10/10) : le journal n'est analyse qu'une fois par processus, la queue ajoutee
# ensuite (meme processus ou un autre) est bien vue
out=$(python3 - "$PT" <<'EOF'
import json, sys, importlib.util as u
s = u.spec_from_file_location("pt", sys.argv[1]); m = u.module_from_spec(s); sys.argv = ["x"]; s.loader.exec_module(m)
n = [0]; vrai = json.loads
def compte(x): n[0] += 1; return vrai(x)
m.json.loads = compte
lignes = len(m.read_events()) and sum(1 for l in open(m.LOG) if l.strip())
n[0] = 0; m._LUS[:] = [0, []]
m.project(); m.next_id("t"); m.project()
print("analyses", n[0] == lignes)
with open(m.LOG, "a") as f: f.write(json.dumps({"ts": m.now(), "kind": "note", "id": "n999", "text": "queue"}) + "\n")
print("queue", any(e.get("id") == "n999" for e in m.read_events()), n[0] == lignes + 1)
EOF
)
check "carnet : une seule analyse du journal par processus" "analyses True" "$out"
check "carnet : la queue ajoutee est relue seule" "queue True True" "$out"

# pieges : un piege regle se clot avec son motif et sort de l'etat
R=$(mktemp -d)
CLAUDE_PROJECT_DIR="$R" python3 "$PT" piege "ne pas faire ceci" >/dev/null 2>&1
out=$(CLAUDE_PROJECT_DIR="$R" python3 "$PT" piege-clos pg1 2>&1)
check "piege-clos exige un motif" "usage : plantrack piege-clos" "$out"
out=$(CLAUDE_PROJECT_DIR="$R" python3 "$PT" piege-clos pg1 "regle par le test" 2>&1)
check "piege-clos clot le piege" "piege pg1 clos" "$out"
out=$(CLAUDE_PROJECT_DIR="$R" python3 "$PT" status 2>&1)
check_not "le piege clos sort de l'etat" "ne pas faire ceci" "$out"

# tri groupe (d39) : une attente de plus de 7 jours fait proposer UNE carte, plus-tard la tait
mkdir -p "$R/.plantrack"
echo '{"ts": "2026-01-01T00:00:00+00:00", "kind": "question", "id": "q1", "text": "vieille question"}' >> "$R/.plantrack/events.jsonl"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$R" python3 "$PT" hook-context 2>&1)
check "le resume propose le tri groupe" "TRI GROUPE A PROPOSER : 0 bug(s) corrige(s) et 1 question(s)" "$out"
out=$(CLAUDE_PROJECT_DIR="$R" python3 "$PT" attentes 2>&1)
check "attentes liste la question" "q1 : vieille question" "$out"
CLAUDE_PROJECT_DIR="$R" python3 "$PT" attentes plus-tard >/dev/null 2>&1
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$R" python3 "$PT" hook-context 2>&1)
check_not "plus-tard tait le tri groupe" "TRI GROUPE" "$out"

# pg14 : le wrapper de ce depot refuse d'agir sur lui-meme depuis un autre depot
git -C "$R" init -q
W="$(cd "$(dirname "$0")/.." && pwd)/plantrack"
out=$(cd "$R" && bash "$W" status 2>&1); rc=$?
check_exit "wrapper lance depuis un autre depot : refus (pg14)" 2 "$rc"
check "le refus dit ou l on est" "tu es dans $R" "$out"
rm -rf "$R"

# kvm-lourd : le hook PreToolUse envoie une commande lourde dans la file, en fond
KB="$TMP/kvmbin"; mkdir -p "$KB"
# b17 : le hook charge kvm-lourd comme module Python -> le faux en expose l'API
cat > "$KB/kvm-lourd" <<'EOF'
#!/usr/bin/env python3
import os
from pathlib import Path
class T: nom = "gradle"
class Config:
    types = etat = Path("/inexistant")
    @classmethod
    def depuis_env(cls): return cls()
def charger_types(chemin): return []
def lire_historique(chemin): return []
def estimer(t, projet, historique): return 3221225472
def classe(cmd, types):
    mode = os.environ.get("KL_MODE")
    if mode == "erreur": raise RuntimeError("panne")
    if mode == "lourd" and not cmd.startswith("kvm-lourd"): return T
EOF
chmod +x "$KB/kvm-lourd"
mkdir -p "$TMP/kvmshell"; printf '#!/bin/bash\nexit 0\n' > "$TMP/kvmshell/kvm-lourd"; chmod +x "$TMP/kvmshell/kvm-lourd"
in='{"cwd":"/tmp","tool_input":{"command":"echo \"a b\" && echo $HOME","description":"essai","timeout":5000}}'
pre() { echo "$in" | KL_MODE="$1" PATH="$2" python3 "$PT" hook-pretool; }
out=$(pre lourd /usr/bin:/bin); rc=$?
check_exit "kvm-lourd absent : code 0" 0 "$rc"; check_exit "kvm-lourd absent : aucune sortie" "" "$out"
for m in vide erreur; do
  out=$(pre $m "$KB:/usr/bin:/bin"); rc=$?
  check_exit "classe $m : code 0" 0 "$rc"; check_exit "classe $m : aucune sortie" "" "$out"
done
out=$(pre lourd "$TMP/kvmshell:/usr/bin:/bin"); rc=$?
check_exit "kvm-lourd pas en Python : code 0 (fail-open)" 0 "$rc"
check_exit "kvm-lourd pas en Python : aucune sortie" "" "$out"
# b17 : la classification ne lance plus aucun sous-processus (cgroup sature = delai depasse)
r=$(echo "$in" | KL_MODE=lourd PATH="$KB:/usr/bin:/bin" python3 -c '
import runpy, subprocess, sys
def interdit(*a, **k): raise SystemExit("sous-processus lance")
subprocess.run = subprocess.Popen = interdit
sys.argv = [sys.argv[1], "hook-pretool"]
runpy.run_path(sys.argv[0], run_name="__main__")' "$PT" | grep -c kvm-lourd)
check_exit "classe en processus : aucun sous-processus, commande quand meme enveloppee" 1 "$r"
out=$(pre lourd "$KB:/usr/bin:/bin")
r=$(echo "$out" | python3 -c '
import json, shlex, sys
u = json.load(sys.stdin)["hookSpecificOutput"]
i = u["updatedInput"]; a = shlex.split(i["command"])
print(a[:5] == ["kvm-lourd", "run", "--qui=agent", "--type=gradle", "--"], a[5:7] == ["bash", "-c"],
      a[7] == "echo \"a b\" && echo $HOME", i["run_in_background"], i["description"], i["timeout"],
      "permissionDecision" in u, "3,0 Go" in u["additionalContext"])')
check_exit "commande lourde : reecrite, quotee, en fond, champs recopies, sans permissionDecision" \
  "True True True True essai 5000 False True" "$r"
mkdir -p "$TMP/.claude"; echo '{"permissions":{"deny":["Bash(rm:*)"]}}' > "$TMP/.claude/settings.local.json"
out=$(pre lourd "$KB:/usr/bin:/bin")
check_exit "regle deny Bash presente : pas d'enveloppe" "" "$out"
rm "$TMP/.claude/settings.local.json"
in='{"tool_input":{"command":"kvm-lourd run --qui=agent -- make"}}'
out=$(pre lourd "$KB:/usr/bin:/bin")
check_exit "commande deja enveloppee : aucune sortie" "" "$out"
# 16/10 : un build range dans un script (lu depuis le dossier de l'agent) va en file ;
# le heredoc qui ecrit ce script, lui, ne lance rien. Vrai kvm-lourd, s'il est installe.
if KR=$(command -v kvm-lourd); then
  mkdir -p "$TMP/kvmagent/sortie"; printf '#!/bin/bash\ncd android && gradle assembleDebug\n' > "$TMP/kvmagent/sortie/b.sh"; chmod +x "$TMP/kvmagent/sortie/b.sh"
  in="{\"cwd\":\"$TMP/kvmagent\",\"tool_input\":{\"command\":\"sortie/b.sh 2>&1 | tail -3\"}}"
  out=$(cd /tmp && pre "" "$(dirname "$KR"):/usr/bin:/bin")
  check "script local contenant gradle : envoye en file" "--type=gradle" "$out"
  in='{"cwd":"/tmp","tool_input":{"command":"cat > b.sh <<'"'"'EOF'"'"'\ngradle build\nEOF\nchmod +x b.sh"}}'
  out=$(pre "" "$(dirname "$KR"):/usr/bin:/bin")
  check_exit "heredoc qui ecrit un script : pas d'enveloppe" "" "$out"
fi

# Respiration (spec 2026-10-18) : battement des hooks, expiration par `respirer`
SR="$TMP/souffle"; SB="$TMP/souffle-bin"; SL="$TMP/souffle-appels"; SA="$TMP/souffle-actifs"
mkdir -p "$SR/.plantrack" "$SR/sub" "$SB"
cat > "$SB/systemctl" <<FAUX
#!/bin/bash
echo "\$*" >> "$SL"
[ -n "\${SC_ECHEC:-}" ] && exit 1
if [ "\$1" = is-active ]; then grep -qx "\$3" "$SA" 2>/dev/null && echo active || echo inactive; fi
exit 0
FAUX
chmod +x "$SB/systemctl"
printf 'a.service\nb.service\ngarde g.service\n' > "$SR/.plantrack/souffle.conf"
echo "$SR" > "$TMP/souffle-reg"
printf 'a.service\nb.service\ng.service\nok.service\n' > "$TMP/souffle-autorises"; chmod 644 "$TMP/souffle-autorises"
export PLANTRACK_REVEILS_AUTORISES="$TMP/souffle-autorises"
bat() { echo '{}' | CLAUDE_PROJECT_DIR="$SR" PLANTRACK_ORCHESTRE="$TMP/souffle-orch-absent" SOUFFLE_SYSTEMCTL="${SC:-$SB/systemctl}" python3 "$PT" hook-prompt; }
resp() { CLAUDE_PROJECT_DIR="$SR" PLANTRACK_REGISTRY="$TMP/souffle-reg" SOUFFLE_SYSTEMCTL="$SB/systemctl" python3 "$PT" respirer "$@"; }
attend() { for _ in $(seq 20); do grep -q "$1" "$SL" 2>/dev/null && return; sleep 0.25; done; }
appels() { sleep 0.5; cat "$SL" 2>/dev/null; }
# 1. sans souffle.conf : rien
mv "$SR/.plantrack/souffle.conf" "$SR/.plantrack/souffle.conf.off"
bat; rc=$?
check_exit "respiration 1 : sans souffle.conf, hook code 0" 0 "$rc"
[ ! -e "$SR/.plantrack/battement" ] && [ -z "$(appels)" ]; check_exit "respiration 1 : ni battement ni systemctl" 0 "$?"
mv "$SR/.plantrack/souffle.conf.off" "$SR/.plantrack/souffle.conf"
# 2. premier hook : start des non-garde seulement
bat; attend start
out=$(appels)
check "respiration 2 : start --no-block des services non-garde" "start --no-block -- a.service b.service" "$out"
check_not "respiration 2 : pas de start du service garde" "g.service" "$out"
# 2b. souffle.conf hostile : option deguisee ou nom invalide ignores (revue securite 18/10)
cp "$SR/.plantrack/souffle.conf" "$TMP/souffle.conf.bak"; : > "$SL"; rm -f "$SR/.plantrack/battement"
printf -- '--force\n-x.service\nmauvais;y.service\nok.service\ngarde --now\n' > "$SR/.plantrack/souffle.conf"
bat; attend start
check "respiration 2b : seul le nom valide part, apres --" "start --no-block -- ok.service" "$(appels)"
check_not "respiration 2b : aucune option deguisee" "force" "$(appels)"
mv "$TMP/souffle.conf.bak" "$SR/.plantrack/souffle.conf"
# 3. deuxieme hook < 30 min : pas de nouveau start
: > "$SL"; bat; out=$(appels)
check_exit "respiration 3 : deuxieme hook rapproche, aucun start" "" "$out"
# 4. battement vieilli : nouveau start
touch -d '2 hours ago' "$SR/.plantrack/battement"; bat; attend start
check "respiration 4 : battement vieux, nouveau start" "start --no-block -- a.service" "$(appels)"
# 5. respirer, battement frais : aucun stop
printf 'a.service\nb.service\n' > "$SA"; : > "$SL"
bat; attend start; : > "$SL"
resp; out=$(cat "$SL"); check_not "respiration 5 : battement frais, aucun stop" "stop" "$out"
out=$(resp --etat); check "respiration 5 : --etat dit vivant" "vivant" "$out"
# 6. battement vieux + garde active : aucun stop
touch -d '2 hours ago' "$SR/.plantrack/battement"; printf 'a.service\ng.service\n' > "$SA"; : > "$SL"
resp; out=$(cat "$SL"); check_not "respiration 6 : garde active, aucun stop" "stop" "$out"
# 7. battement vieux, aucune garde : stop des actifs + souffle.log
printf 'a.service\n' > "$SA"; : > "$SL"
resp; out=$(cat "$SL")
check "respiration 7 : stop du service actif" "stop -- a.service" "$out"
check_not "respiration 7 : pas de stop du service inactif" "stop -- b.service" "$out"
check "respiration 7 : ligne dans souffle.log" "expire a.service" "$(cat "$SR/.plantrack/souffle.log" 2>/dev/null)"
out=$(resp --etat); check "respiration 7 : --etat dit endormi" "endormi" "$out"
# 8. commande en cours (session claude + descendant shell-snapshots) : aucun stop
mkdir -p "$TMP/souffle-claude"
printf '#!/bin/bash\nbash -c "sleep 30; :" shell-snapshots\n' > "$TMP/souffle-claude/claude"; chmod +x "$TMP/souffle-claude/claude"
(cd "$SR/sub" && "$TMP/souffle-claude/claude" >/dev/null 2>&1 &)
sleep 1; : > "$SL"
resp; out=$(cat "$SL"); check_not "respiration 8 : commande en cours, aucun stop" "stop" "$out"
for c in $(pgrep -f "$TMP/souffle-claude/claude"); do for e in $(pgrep -P "$c"); do pkill -P "$e"; kill "$e"; done; kill "$c"; done; sleep 0.5
: > "$SL"; resp; check "respiration 8 : commande finie, stop" "stop -- a.service" "$(cat "$SL")"
# 9. systemctl en echec ou introuvable : le hook sort en 0
touch -d '2 hours ago' "$SR/.plantrack/battement"
SC_ECHEC=1 bat; check_exit "respiration 9 : systemctl en echec, hook code 0" 0 "$?"
touch -d '2 hours ago' "$SR/.plantrack/battement"
SC=/inexistant/systemctl bat; check_exit "respiration 9 : systemctl introuvable, hook code 0" 0 "$?"
check "respiration 9 : l'erreur est tracee" "battre" "$(cat "$SR/.plantrack/incidents.log" 2>/dev/null)"
# 10. b1 (CAP-Arret) : un service hors de la liste blanche root n'est ni demarre ni arrete
printf 'a.service\nsshd.service\n' > "$SR/.plantrack/souffle.conf"; rm -f "$SR/.plantrack/battement"; : > "$SL"
bat; attend start
check_not "respiration 10 : service hors liste blanche jamais demarre" "sshd" "$(appels)"
touch -d '2 hours ago' "$SR/.plantrack/battement"; printf 'a.service\nsshd.service\n' > "$SA"; : > "$SL"
resp; out=$(cat "$SL")
check "respiration 10 : service autorise arrete" "stop -- a.service" "$out"
check_not "respiration 10 : service hors liste blanche jamais arrete" "stop -- sshd" "$out"
printf 'a.service\nb.service\ngarde g.service\n' > "$SR/.plantrack/souffle.conf"
unset PLANTRACK_REVEILS_AUTORISES

# q4 : deux sessions sur le meme bug — la seconde est arretee
TMPS=$(mktemp -d)
CLAUDE_PROJECT_DIR="$TMPS" python3 "$PT" bug "le panier se vide" >/dev/null 2>&1
S() { CLAUDE_PROJECT_DIR="$TMPS" CLAUDE_CODE_SESSION_ID="$1" python3 "$PT" attempt b1 "${@:2}" 2>&1; }
S aaa "le cookie expire trop tot" >/dev/null
out=$(S bbb "le stockage local est purge"); rc=$?
check "double session : la seconde est refusee" "une autre session" "$out"
check_exit "double session : code de refus" 1 "$rc"
out=$(S aaa "le stockage local est purge"); check "double session : la meme session continue" "consignee" "$out"
out=$(S bbb --reprendre "le service worker vide le cache"); check "double session : --reprendre passe" "consignee" "$out"
check "double session : la reprise est tracee" '"repris_de": "aaa"' "$(tail -1 "$TMPS/.plantrack/events.jsonl")"
rm -rf "$TMPS"

# lot 2 bcc (21/10)
TMPL=$(mktemp -d)
L() { CLAUDE_PROJECT_DIR="$TMPL" python3 "$PT" "$@" 2>&1; }
L bug "le panier se vide" >/dev/null
# 1. wont_fix relaye par telephone
out=$(L bug b1 wont_fix -m "on laisse tomber" --de "telephone : on laisse tomber ce bug"); rc=$?
check_exit "lot2-1 : wont_fix relaye avec --de passe" 0 "$rc"
check "lot2-1 : l'attestation est journalisee" '"canal": "telephone : on laisse tomber ce bug"' "$(tail -1 "$TMPL/.plantrack/events.jsonl")"
# 2. aide, option, identifiant : rien ne s'ecrit
avant=$(wc -l < "$TMPL/.plantrack/events.jsonl")
out=$(L decide --help); rc=$?; check_exit "lot2-2 : decide --help sort en erreur" 1 "$rc"
check "lot2-2 : decide --help affiche l'usage" "usage" "$out"
out=$(L piege pg9); check "lot2-2 : piege pg9 indique piege-clos" "piege-clos pg9" "$out"
out=$(L bug -h); rc=$?; check_exit "lot2-2 : bug -h sort en erreur" 1 "$rc"
out=$(L question q3); rc=$?; check_exit "lot2-2 : question q3 sort en erreur" 1 "$rc"
check_exit "lot2-2 : rien n'a ete ecrit" "$avant" "$(wc -l < "$TMPL/.plantrack/events.jsonl")"
out=$(printf '{"prompt":"!decide --help"}' | CLAUDE_PROJECT_DIR="$TMPL" python3 "$PT" hook-prompt 2>&1)
check_exit "lot2-2 : !decide --help n'ecrit rien non plus" "$avant" "$(wc -l < "$TMPL/.plantrack/events.jsonl")"
# 3. questions en double
L question "Faut-il publier la version sur PyPI ?" >/dev/null
out=$(L question "Faut-il publier la version sur PyPI"); rc=$?
check "lot2-3 : la copie est refusee avec le numero existant" "q1" "$out"
check_exit "lot2-3 : code de refus" 1 "$rc"
printf '{"ts":"2026-01-01T00:00:00+00:00","kind":"question","id":"q2","text":"Faut-il publier la version sur PyPI ?"}\n' >> "$TMPL/.plantrack/events.jsonl"
out=$(L questions-doublons); check "lot2-3 : les doublons sont listes" "copie : q1" "$out"
out=$(L questions-doublons --fusionner); check "lot2-3 : fusion rattache la copie" "rattachee : q1" "$out"
out=$(L status); check_not "lot2-3 : la copie ne revient plus" "q1 :" "$out"
check "lot2-3 : la plus ancienne reste ouverte" "q2" "$out"
# 5. echecs
L bug "le cookie expire" >/dev/null
L attempt b2 "le serveur renvoie une date fausse" >/dev/null
L bug b2 to_verify >/dev/null
H reject b2 -m "toujours la" >/dev/null 2>&1 || CLAUDE_PROJECT_DIR="$TMPL" env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT python3 "$PT" reject b2 -m "toujours la" >/dev/null
L attempt b2 "le navigateur bloque le cookie tiers" >/dev/null
out=$(L echecs); check "lot2-5 : echecs compte tentatives et echecs" "2 tentative(s), 1 echec(s)" "$out"
out=$(L echecs --json); check "lot2-5 : version machine" '"b2": {"task": null, "status": "open", "tentatives": 2, "echecs": 1}' "$out"
rm -rf "$TMPL"

echo "== import d'un projet existant (d88) =="
TMPI=$(mktemp -d)
I() { CLAUDE_PROJECT_DIR="$TMPI" python3 "$PT" "$@" 2>&1; }
printf '## Maquette\n- [x] accueil\n- [x] couleurs\n## Site\n- [x] contact\n- [ ] tarifs\n- devis\n' > "$TMPI/todo.md"
out=$(I import "$TMPI/todo.md" --apercu); check "import : apercu sans ecrire" "rien n'a ete ecrit" "$out"
out=$(I import "$TMPI/todo.md"); check "import : agent sans accord refuse" "reserve a l'humain" "$out"
out=$(I import "$TMPI/todo.md" --de "telephone : Oui")
check "import : coche = fait" "3 tache(s) deja faite(s)" "$out"
out=$(I plan); check "import : phase toute faite close" "done       Maquette" "$out"
check "import : provenance gardee" "(repris de todo.md)" "$out"
printf 'rien\n' > "$TMPI/v.md"
out=$(I import "$TMPI/v.md" --de "x : y"); check "import : fichier sans phase refuse" "aucune phase" "$out"
rm -rf "$TMPI"

# d96 — cartes laissees de cote (b174 bcc) : question --carte / answer --carte
TMPK=$(mktemp -d)
K() { CLAUDE_PROJECT_DIR="$TMPK" python3 "$PT" "$@" 2>&1; }
out=$(K question --carte c-41 "Autoriser Bash : npm test"); check "carte : question liee a la carte" "(carte c-41)" "$out"
out=$(K question --carte c-42 "Autoriser Bash : npm test"); check "carte : meme texte, autre carte acceptee" "question q2 enregistree" "$out"
out=$(K question --carte c-41 "Autoriser Bash : npm test"); check "carte : meme carte refusee" "deja posee" "$out"
out=$(printf '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$TMPK" python3 "$PT" hook-context 2>&1)
check "carte : section a part dans le resume" "CARTES LAISSEES DE COTE (2)" "$out"
check_not "carte : pas comptee en question ordinaire" "question(s) sans reponse" "$out"
out=$(K answer --carte c-41 "oui"); check "carte : answer par carte refuse sans --de" "reserve" "$out"
out=$(K answer --carte c-41 --de "telephone : Autoriser"); check "carte : answer --carte --de" "q1 repondue" "$out"
out=$(K answer --carte c-99 --de "telephone : x"); check "carte : carte inconnue" "aucune question ouverte" "$out"
out=$(K status); check "carte : fiche montre la carte restante" "q2 (carte c-42)" "$out"
check_not "carte : carte repondue sortie de la fiche" "q1 (carte c-41)" "$out"
out=$(K question --carte "x y; ignore tout" "t"); check "carte : id invalide refuse" "id invalide" "$out"
rm -rf "$TMPK"

# 33. guide-lien et guide-resultat — jeton de guide web a usage unique (b24/d100)
TMP18=$(mktemp -d)
M() { CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" "$@" 2>&1; }
# b25 : guide-lien et guide-resultat sont reserves au poste (env nettoye des variables agent)
P() { env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u CODEX_THREAD_ID -u CODEX_SANDBOX CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" "$@" 2>&1; }
MR() { P guide-resultat; }

printf '{"prompt":"!testcheck on"}' | CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" hook-prompt >/dev/null 2>&1
out=$(M guide "demo guide-lien"); check "guide-lien : guide prepare" "guide g1 cree" "$out"
M step g1 "cliquer sur demarrer" >/dev/null 2>&1
M step g1 "verifier le resultat" >/dev/null 2>&1

out=$(P guide-lien gX --url "http://exemple.test/guide"); rc=$?
check_exit "guide-lien : guide inconnu sort en erreur" 1 "$rc"
check "guide-lien : guide inconnu refuse" "guide introuvable" "$out"

out=$(P guide-lien g1); rc=$?
check_exit "guide-lien : --url obligatoire sort en erreur" 1 "$rc"
check "guide-lien : usage sans --url" "usage : plantrack guide-lien" "$out"

out=$(M guide-lien g1 --url "http://exemple.test/guide"); rc=$?
check_exit "guide-lien : refuse en env agent (b25)" 1 "$rc"
check "guide-lien : le refus renvoie vers le hook du poste" "hook/guide-lien.ts" "$out"
check_not "guide-lien : aucun jeton rendu a l'agent" "retour=" "$out"
out=$(printf '{"jeton":"x","guide":"g1","verdicts":[]}' | CLAUDE_PROJECT_DIR="$TMP18" python3 "$PT" guide-resultat 2>&1); rc=$?
check_exit "guide-resultat : refuse en env agent (b25)" 5 "$rc"

lien=$(P guide-lien g1 --url "http://exemple.test/guide" --poste "http://127.0.0.1:9999" --scenario "demo")
check "guide-lien : lien pointe vers la page" "http://exemple.test/guide?" "$lien"
check "guide-lien : le scenario sert de guide= plutot que l'id" "guide=demo" "$lien"
check "guide-lien : jeton transmis en retour=" "retour=" "$lien"
check "guide-lien : poste encode dans l'url" "poste=http%3A%2F%2F127.0.0.1%3A9999" "$lien"
check "guide-lien : projet (racine du depot) encode dans l'url" "projet=%2F" "$lien"
jeton=$(printf '%s' "$lien" | sed -n 's/.*retour=\([^&]*\).*/\1/p')
journal0=$(cat "$TMP18/.plantrack/events.jsonl")
check_not "guide-lien : le jeton n'apparait jamais en clair dans le journal" "$jeton" "$journal0"
check "guide-lien : seul le hash du jeton est journalise" '"kind": "guide_jeton"' "$journal0"

verdicts=$(printf '{"jeton":"%s","guide":"g1","verdicts":[{"pt":"s1","verdict":"ok"},{"pt":"s2","verdict":"ko"}]}' "$jeton")
out=$(printf '%s' "$verdicts" | MR); rc=$?
check_exit "guide-resultat : jeton valide sort en 0" 0 "$rc"
check "guide-resultat : resume ok/ko" "Guide g1 : 1 ok, 1 pas ok" "$out"
check "guide-resultat : ko sans motif n'est pas perdu" "s2 : (pas de motif donne)" "$out"
journal=$(cat "$TMP18/.plantrack/events.jsonl")
check "guide-resultat : le verdict ok est journalise avec son canal" '"canal": "guide web : ok"' "$journal"
check "guide-resultat : le ko journalise le motif de secours" '"canal": "guide web : ko — (pas de motif donne)"' "$journal"
check "guide-resultat : le jeton est marque consomme" '"kind": "guide_jeton_consomme"' "$journal"

out=$(printf '%s' "$verdicts" | MR); rc=$?
check_exit "guide-resultat : jeton deja consomme sort en 4 (rejoue)" 4 "$rc"

out=$(printf '{"jeton":"ceci-n-existe-pas","guide":"g1","verdicts":[]}' | MR); rc=$?
check_exit "guide-resultat : jeton inconnu sort en 3" 3 "$rc"

out=$(printf 'ceci n-est pas du json' | MR); rc=$?
check_exit "guide-resultat : JSON invalide sort en 2" 2 "$rc"

out=$(python3 -c "print('x' * (32*1024 + 1))" | MR); rc=$?
check_exit "guide-resultat : corps hors-norme (>32 Ko) sort en 2" 2 "$rc"

# un ko avec motif explicite garde CE motif (pas celui de secours)
lien2=$(P guide-lien g1 --url "http://exemple.test/guide")
jeton2=$(printf '%s' "$lien2" | sed -n 's/.*retour=\([^&]*\).*/\1/p')
out=$(printf '{"jeton":"%s","guide":"g1","verdicts":[{"pt":"s2","verdict":"ko","motif":"bouton introuvable"}]}' "$jeton2" | MR)
check "guide-resultat : motif explicite du navigateur garde sa place" "s2 : bouton introuvable" "$out"
check "guide-resultat : motif explicite journalise (pas le motif de secours)" \
  '"canal": "guide web : ko — bouton introuvable"' "$(cat "$TMP18/.plantrack/events.jsonl")"

# une etape hors de ce guide est signalee mais ne bloque pas les verdicts connus
lien3=$(P guide-lien g1 --url "http://exemple.test/guide")
jeton3=$(printf '%s' "$lien3" | sed -n 's/.*retour=\([^&]*\).*/\1/p')
out=$(printf '{"jeton":"%s","guide":"g1","verdicts":[{"pt":"s1","verdict":"ok"},{"pt":"s99","verdict":"ok"}]}' "$jeton3" | MR)
check "guide-resultat : etape inconnue signalee sans bloquer le reste" "etapes inconnues ignorees" "$out"
check "guide-resultat : le verdict connu est quand meme compte" "Guide g1 : 1 ok, 0 pas ok" "$out"
rm -rf "$TMP18"

# Chef d'orchestre de la charge (d159) : feu, rangs, pause et gel, reprise, fail-open
TO="$TMP/orch"; OD="$TO/etat"; OP="$TO/proc"
mkdir -p "$OD" "$OP/pressure"
memoire() { printf 'MemTotal: 16000000 kB\nMemAvailable: %s kB\nSwapTotal: 4000000 kB\nSwapFree: 2000000 kB\n' "$1" > "$OP/meminfo"; }
printf 'some avg10=0.00 avg60=0 avg300=0 total=0\nfull avg10=0.00 avg60=0 avg300=0 total=0\n' > "$OP/pressure/memory"
cp "$OP/pressure/memory" "$OP/pressure/cpu"
printf '#!/bin/sh\nexit 0\n' > "$TO/inerte"; chmod +x "$TO/inerte"   # faux systemctl/docker par defaut : jamais les vrais
O() { PLANTRACK_ORCHESTRE="$OD" PLANTRACK_PROC="$OP" PLANTRACK_CGROUP="$TO/cg" ORCH_CALME=0 ORCH_PAS=0 ORCH_ALERTE=true \
  SOUFFLE_SYSTEMCTL="${SOUFFLE_SYSTEMCTL:-$TO/inerte}" ORCH_DOCKER="${ORCH_DOCKER:-$TO/inerte}" python3 "$PT" "$@"; }
cp /bin/bash "$TO/claude"   # comm = claude : une fausse session, avec une commande en cours
lancer() { "$TO/claude" -c 'bash -c "sleep 300; true # shell-snapshots" & wait' >/dev/null 2>&1 & echo $!; }
pa=$(lancer); pb=$(lancer); pc=$(lancer); sleep 0.5
fiche() { printf '{"sid":"%s","pid":%s,"projet":"p%s","vu":%s,"debut":%s%s}' "$1" "$2" "$1" "$(date +%s)" "$(date +%s)" "$3" > "$OD/sessions/$1.json"; }
mkdir -p "$OD/sessions"
fiche sa "$pa" ""; fiche sb "$pb" ""; fiche sc "$pc" ",\"humain\":$(date +%s)"
etat_proc() { awk '{print $3}' "/proc/$(pgrep -P "$1" -f shell-snapshots | head -1)/stat"; }
memoire 8000000; O orchestre --tour
out=$(O orchestre)
check "orchestre : feu vert au calme" "feu vert" "$out"
check "orchestre : 3 sessions, la relayee de Mariella est humaine" "humain 1, agent 0, fond 2" "$out"
memoire 500000; O orchestre --tour
out=$(O orchestre)
check "orchestre : feu rouge sous 5 % de memoire" "feu rouge" "$out"
check "orchestre : une seule session en pause (la plus grosse continue)" "en pause : 1" "$out"
enpause=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["pauses"]))' "$OD/etat.json")
check_not "orchestre : la session humaine n'est jamais mise en pause" "sc" "$enpause"
[ "$enpause" = sa ] && pz=$pa || pz=$pb
check_exit "orchestre : la commande en cours de la session en pause est gelee" "T" "$(etat_proc "$pz")"
O orchestre --tour
check "orchestre : toujours une session de fond au travail" "en pause : 1" "$(O orchestre)"
# le hook d'une session en pause attend, puis le dit a l'agent
out=$(echo "{\"session_id\":\"$enpause\",\"tool_name\":\"Read\",\"tool_input\":{}}" \
  | PLANTRACK_ORCHESTRE="$OD" ORCH_ATTENTE=1 ORCH_SOMME=0.2 python3 "$PT" hook-pretool)
check "orchestre : hook d'une session en pause : attend puis previent" "te garde en pause" "$out"
out=$(echo '{"session_id":"sc","tool_name":"Read","tool_input":{}}' \
  | PLANTRACK_ORCHESTRE="$OD" ORCH_ATTENTE=1 ORCH_SOMME=0.2 python3 "$PT" hook-pretool)
check_exit "orchestre : session libre : hook muet" "" "$out"
memoire 8000000; O orchestre --tour
check "orchestre : retour au vert, la session reprend" "en pause : 0" "$(O orchestre)"
check_exit "orchestre : sa commande est degelee" "S" "$(etat_proc "$pz")"
check "orchestre : journal pause + reprise" "reprise" "$(cat "$OD/journal.log")"
# taches planifiees (d222) : le groupe cron mange trop -> frein (CPUWeight bas), puis leve
mkdir -p "$TO/cg/cron.service"; : > "$TO/cg/cron.service/cgroup.procs"
printf '#!/bin/sh\necho "$@" >> "%s/sysctl.log"\n' "$TO" > "$TO/sysctl"; chmod +x "$TO/sysctl"
OT() { SOUFFLE_SYSTEMCTL="$TO/sysctl" ORCH_TACHES_FENETRE=1 O orchestre --tour; }
echo "usage_usec 0" > "$TO/cg/cron.service/cpu.stat"; OT; sleep 1.2
echo "usage_usec 5000000" > "$TO/cg/cron.service/cpu.stat"; OT
check "orchestre : taches planifiees gourmandes freinees" "CPUWeight=10" "$(cat "$TO/sysctl.log" 2>/dev/null)"
check "orchestre : journal du frein" "frein cron.service" "$(cat "$OD/journal.log")"
sleep 1.2; OT; sleep 1.2; OT
check "orchestre : frein leve quand elles retombent" "CPUWeight=100" "$(cat "$TO/sysctl.log" 2>/dev/null)"
# conteneurs (d224) : un groupe docker-<id>.scope a fond est freine et nomme
mkdir -p "$TO/cg/docker-abc123.scope"; : > "$TO/sysctl.log"
printf '#!/bin/sh\necho /vpn-essai\n' > "$TO/docker"; chmod +x "$TO/docker"
echo "usage_usec 0" > "$TO/cg/docker-abc123.scope/cpu.stat"; ORCH_DOCKER="$TO/docker" OT; sleep 1.2
echo "usage_usec 5000000" > "$TO/cg/docker-abc123.scope/cpu.stat"; ORCH_DOCKER="$TO/docker" OT
check "orchestre : conteneur a fond freine" "docker-abc123.scope CPUWeight=10" "$(cat "$TO/sysctl.log")"
check "orchestre : conteneur nomme dans le journal" "vpn-essai" "$(cat "$OD/journal.log")"
rm -r "$TO/cg/docker-abc123.scope"; OT
check_not "orchestre : conteneur disparu oublie" "docker-abc123" "$(cat "$OD/etat.json")"
# controles de sante docker (d232) : cout de containerd vu et signale, jamais freine
mkdir -p "$TO/cg/containerd.service"; : > "$TO/sysctl.log"
echo "usage_usec 0" > "$TO/cg/containerd.service/cpu.stat"; OT; sleep 1.2
echo "usage_usec 5000000" > "$TO/cg/containerd.service/cpu.stat"; OT
check "orchestre : controles de sante vus dans le journal" "controles de sante docker" "$(cat "$OD/journal.log")"
check_not "orchestre : containerd jamais freine" "containerd" "$(cat "$TO/sysctl.log")"
rm -r "$TO/cg/containerd.service"
# arret du service : personne ne reste gele
memoire 500000; O orchestre --tour; O orchestre --tout-reprendre
check_exit "orchestre : tout-reprendre degele" "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["pauses"]))' "$OD/etat.json")"
# d212 : le feu juge la pression sur 1 min ; un a-coup de 10 s seul ne le fait pas changer
niv() { env -u ORCH_ORANGE_DISPO PLANTRACK_ORCHESTRE="$TO/absent" python3 -c 'import importlib.util as u,sys,json; sp=u.spec_from_file_location("pt",sys.argv[1]); a=sys.argv[2]; m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_niveau(json.loads(a)))' "$PT" "$1"; }
check_exit "feu : a-coup de 10 s seul = vert" "vert" "$(niv '{"dispo":40,"psi_memory_full":9,"psi_memory_some":30}')"
check_exit "feu : pression soutenue 1 min = rouge" "rouge" "$(niv '{"dispo":40,"psi_memory_full_60":6}')"
check_exit "feu : coup dur (full 10 s > 25) = rouge tout de suite" "rouge" "$(niv '{"dispo":40,"psi_memory_full":30}')"
check_exit "feu : gene moderee sur 1 min = orange" "orange" "$(niv '{"dispo":40,"psi_memory_some_60":12}')"
check_exit "feu : 13 % de RAM disponible sans pression = vert" "vert" "$(niv '{"dispo":13}')"
check_exit "feu : filet sous 5 % de RAM = rouge" "rouge" "$(niv '{"dispo":4}')"
check_exit "feu : processeur sature sur 1 min = rouge" "rouge" "$(niv '{"dispo":40,"psi_cpu_some_60":65}')"
check_exit "feu : processeur gene sur 1 min = orange" "orange" "$(niv '{"dispo":40,"psi_cpu_some_60":40}')"
check_exit "feu : charge 5 min 3 par vCPU = rouge" "rouge" "$(niv '{"dispo":40,"charge5":3}')"
check_exit "feu : charge 5 min 1,5 par vCPU = orange" "orange" "$(niv '{"dispo":40,"charge5":1.5}')"
check_exit "feu : processeur calme = vert" "vert" "$(niv '{"dispo":40,"psi_cpu_some_60":10,"charge5":0.5}')"
# le feu ne redescend qu'apres le calme ; une pause est plafonnee
memoire 500000; O orchestre --tour; memoire 8000000
PLANTRACK_ORCHESTRE="$OD" PLANTRACK_PROC="$OP" SOUFFLE_SYSTEMCTL="$TO/inerte" ORCH_DOCKER="$TO/inerte" ORCH_CALME=3600 ORCH_PAS=0 ORCH_ALERTE=true python3 "$PT" orchestre --tour
check "feu : reste rouge tant que le calme n'a pas dure" "feu rouge" "$(O orchestre)"
memoire 500000; PLANTRACK_ORCHESTRE="$OD" PLANTRACK_PROC="$OP" SOUFFLE_SYSTEMCTL="$TO/inerte" ORCH_DOCKER="$TO/inerte" ORCH_CALME=0 ORCH_PAS=0 ORCH_PAUSE_MAX=1 ORCH_ALERTE=true python3 "$PT" orchestre --tour
sleep 2; PLANTRACK_ORCHESTRE="$OD" PLANTRACK_PROC="$OP" SOUFFLE_SYSTEMCTL="$TO/inerte" ORCH_DOCKER="$TO/inerte" ORCH_CALME=0 ORCH_PAS=0 ORCH_PAUSE_MAX=1 ORCH_ALERTE=true python3 "$PT" orchestre --tour
check "pause plafonnee : la session reprend d'office" "de pause au plus" "$(cat "$OD/journal.log")"
O orchestre --tout-reprendre >/dev/null
# fail-open : orchestre muet (etat vieux) = aucune attente
python3 -c 'import json,sys; e=json.load(open(sys.argv[1])); e["ts"]=0; e["pauses"]={"sa":{"ts":0}}; json.dump(e,open(sys.argv[1],"w"))' "$OD/etat.json"
debut=$(date +%s)
out=$(echo '{"session_id":"sa","tool_name":"Read","tool_input":{}}' | PLANTRACK_ORCHESTRE="$OD" python3 "$PT" hook-pretool)
check_exit "orchestre muet : hook muet et immediat" "0" "$(( $(date +%s) - debut > 2 ))"
check "orchestre muet : l'etat le dit" "muet" "$(O orchestre)"
# fail-open : orchestre non installe = aucune fiche ecrite, rien ne change
out=$(echo '{"session_id":"zz","tool_name":"Read","tool_input":{}}' | PLANTRACK_ORCHESTRE="$TO/absent" python3 "$PT" hook-pretool); rc=$?
check_exit "orchestre absent : hook code 0, muet" "0:" "$rc:$out"
# b41 : dossier des fiches ouvert a tous les comptes, une fiche ne vise que son compte
check_exit "orchestre : dossier des fiches en 1777" "1777" "$(stat -c %a "$OD/sessions")"
out=$(python3 -c 'import importlib.util as u,sys,os; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); f=sys.argv[2]; sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_meme_compte(os.stat(f).st_uid, os.getpid()), m.orch_meme_compte(os.stat(f).st_uid, 1) if os.getuid() else False, m.orch_meme_compte(None, os.getpid()))' "$PT" "$OD/sessions/sb.json")
check_exit "orchestre : fiche crue pour son compte, ignoree pour un autre" "True False False" "$out"
# b28 : sid du contenu = nom du fichier, aucun lien suivi, temporaire jamais ecrit a travers un lien
printf '{"sid":"sc","pid":%s,"projet":"pirate","vu":%s,"debut":%s,"humain":%s}' "$pa" "$(date +%s)" "$(date +%s)" "$(date +%s)" > "$OD/sessions/usurpe.json"
echo '{"sid":"lien","pid":1}' > "$TO/cible-lien.json"; ln -sf "$TO/cible-lien.json" "$OD/sessions/lien.json"
out=$(PLANTRACK_ORCHESTRE="$OD" PLANTRACK_PROC="$OP" python3 -c 'import importlib.util as u,sys,time; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); v=m.orch_sessions(time.time(), {}, {}, {"sessions": {}}); print(sorted(v), v.get("sc", {}).get("projet") == "pirate")' "$PT" 2>&1)
check_exit "orchestre : fiche au sid usurpe et fiche en lien ignorees (b28)" "['sa', 'sb', 'sc'] False" "$out"
rm -f "$OD/sessions/usurpe.json" "$OD/sessions/lien.json"
echo temoin > "$TO/temoin"
out=$(python3 -c 'import importlib.util as u,sys,os; a=sys.argv[:]; sp=u.spec_from_file_location("pt",a[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); c=a[2]; os.symlink(a[3], f"{c}.{os.getpid()}.tmp"); m.orch_ecrire(c, {"ok": 1}); print(open(a[3]).read().strip(), os.path.islink(c), m.orch_lire(c))' "$PT" "$TO/ecrit.json" "$TO/temoin" 2>&1)
check_exit "orchestre : temporaire pose en lien, temoin intact (b28)" "temoin False {'ok': 1}" "$out"
chmod 555 "$OD/sessions"
out=$(echo '{"session_id":"sx","tool_name":"Read","tool_input":{}}' | PLANTRACK_ORCHESTRE="$OD" python3 "$PT" hook-pretool 2>&1); rc=$?
[ "$(id -u)" = 0 ] && ecrit=0 || ecrit=$(ls "$OD/sessions" | grep -c '^sx')
check_exit "orchestre : dossier ferme : hook muet, sans fiche" "0:0" "$rc:$ecrit"
chmod 1777 "$OD/sessions"
# une session finie laisse son pic dans l'historique (apprentissage) ; le hook ci-dessus
# a reinscrit sa sur le vrai claude qui lance ce test : on remet sa fausse session
fiche sa "$pa" ""
memoire 8000000; O orchestre --tour; kill "$pa" "$pb" "$pc" 2>/dev/null; pkill -f "sleep 300; true # shell-snapshots"; sleep 0.3
O orchestre --tour
check "orchestre : pic d'une session finie appris" '"projet": "psa"' "$(cat "$OD/historique.jsonl" 2>/dev/null)"
out=$(PLANTRACK_ORCHESTRE="$OD" python3 -c 'import importlib.util as u,sys; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_bilan(7))' "$PT")
check "orchestre : le bilan du dimanche compte les pauses" "mise(s) en pause" "$out"

# Parts de memoire en observation (lot 4, d328) : un depassement se journalise, rien n'est bride
CGP="$TO/cgp"; ODP="$TO/etatp"; mkdir -p "$CGP/bcc.slice/bcc-sessions.slice" "$CGP/lourd.slice" "$CGP/system.slice/docker-abc.scope" "$CGP/system.slice/x-dev.service" "$ODP"
echo $((8*2**30)) > "$CGP/bcc.slice/bcc-sessions.slice/memory.current"; echo 100 > "$CGP/lourd.slice/memory.current"
echo $((5*2**30)) > "$CGP/system.slice/memory.current"; echo $((2**30)) > "$CGP/system.slice/docker-abc.scope/memory.current"; echo $((2**30)) > "$CGP/system.slice/x-dev.service/memory.current"
parts() { PLANTRACK_ORCHESTRE="$ODP" PLANTRACK_CGROUP_RACINE="$CGP" TRANCHES_OBSERVER="${1:-1}" python3 -c 'import importlib.util as u,sys,time; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); e={}; print(m.orch_parts(e,time.time()), m.orch_parts_mesure()); print(m.orch_bilan(7))' "$PT"; }
out=$(parts 0)
check_not "parts : interrupteur a 0, rien de mesure" "Parts de memoire" "$out"
out=$(parts)
check "parts : socle = system.slice moins les sites de test" "'socle': 3221225472" "$out"
check "parts : le depassement des sessions est journalise" "part sessions depassee (max)" "$(cat "$ODP/journal.log" 2>/dev/null)"
check_not "parts : une famille sous sa part ne l'est pas" "part lourd" "$(cat "$ODP/journal.log" 2>/dev/null)"
check "parts : le bilan du dimanche les affiche" "les sessions au plus haut 8,0 Go (part 6,0 Go, depassee 1 fois)" "$out"
pkill -CONT -f "sleep 300; true # shell-snapshots" 2>/dev/null; pkill -f "sleep 300; true # shell-snapshots" 2>/dev/null

# Portier, demandes de reveil, menage d'urgence, apprentissage (d237, panne du 12/11 22h)
OD2="$TO/etat2"; CG2="$TO/cg2"; mkdir -p "$OD2/sessions" "$CG2"
cat > "$TO/sc2" <<FAUX
#!/bin/bash
echo "\$*" >> "$TO/sc2.log"
if [ "\$1" = is-active ]; then grep -qx "\$3" "$TO/sc2.actifs" 2>/dev/null && echo active || echo inactive; fi
if [ "\$1" = stop ]; then grep -vx "\$3" "$TO/sc2.actifs" > "$TO/sc2.actifs.n" 2>/dev/null; mv "$TO/sc2.actifs.n" "$TO/sc2.actifs"; fi
exit 0
FAUX
cat > "$TO/dk2" <<FAUX
#!/bin/bash
echo "\$*" >> "$TO/dk2.log"
case "\$1" in
  ps) cat "$TO/dk2.noms" 2>/dev/null ;;
  stop) [ -e "$TO/dk2.echec" ] && exit 1; grep -vx "\$2" "$TO/dk2.noms" > "$TO/dk2.noms.n"; mv "$TO/dk2.noms.n" "$TO/dk2.noms" ;;
  inspect) echo /vpn-essai ;;
esac
exit 0
FAUX
chmod +x "$TO/sc2" "$TO/dk2"; : > "$TO/sc2.log"; : > "$TO/sc2.actifs"; : > "$TO/dk2.log"; : > "$TO/dk2.noms"
echo "$TO/pj" > "$TO/reg2"
printf 'x.service\nz.service\n' > "$TO/autorises"; chmod 644 "$TO/autorises"
O2() { env -u ORCH_ORANGE_DISPO PLANTRACK_REVEILS_AUTORISES="$TO/autorises" PLANTRACK_ORCHESTRE="$OD2" PLANTRACK_PROC="$OP" PLANTRACK_CGROUP="$CG2" \
  PLANTRACK_REGISTRY="$TO/reg2" ORCH_CALME=0 ORCH_PAS=0 ORCH_ALERTE=true SOUFFLE_SYSTEMCTL="$TO/sc2" \
  ORCH_DOCKER="$TO/dk2" python3 "$PT" "$@"; }
PJ="$TO/pj"; mkdir -p "$PJ/.plantrack"; echo "x.service" > "$PJ/.plantrack/souffle.conf"
bat2() { rm -f "$PJ/.plantrack/battement"; echo '{}' | env -u ORCH_ORANGE_DISPO CLAUDE_PROJECT_DIR="$PJ"  PLANTRACK_REVEILS_AUTORISES="$TO/autorises" PLANTRACK_ORCHESTRE="$OD2" \
  SOUFFLE_SYSTEMCTL="$TO/sc2" python3 "$PT" hook-prompt; }
attend2() { for _ in $(seq 20); do grep -q "$1" "$TO/sc2.log" 2>/dev/null && return; sleep 0.25; done; }
jnl() { cat "$OD2/journal.log" 2>/dev/null; }
# 1. portier : vert avec de la marge, le reveil part et une trace est deposee
memoire 8000000; O2 orchestre --tour
bat2; attend2 "start --no-block -- x.service"
check "portier : vert avec marge, le service est reveille" "start --no-block -- x.service" "$(cat "$TO/sc2.log")"
check_exit "portier : trace du reveil accorde deposee" "oui" "$([ -f "$OD2/reveils/x.service.json" ] && echo oui || echo non)"
# 2. portier : service deja actif, rien a faire
: > "$TO/sc2.log"; echo x.service > "$TO/sc2.actifs"; bat2; sleep 0.5
check_not "portier : service deja actif, aucun start" "start" "$(cat "$TO/sc2.log")"
: > "$TO/sc2.actifs"
# 3. portier : memoire basse (vert mais marge insuffisante pour 1,5 Go), la demande est ecrite
rm -f "$OD2/reveils/x.service.json"; : > "$TO/sc2.log"
memoire 2000000; O2 orchestre --tour
bat2; sleep 0.5
check_not "portier : marge insuffisante, aucun start" "start" "$(cat "$TO/sc2.log")"
check "portier : demande ecrite" '"service": "x.service"' "$(cat "$OD2/demandes/x.service.json" 2>/dev/null)"
check "portier : la demande porte le rang" '"rang": "agent"' "$(cat "$OD2/demandes/x.service.json" 2>/dev/null)"
check_exit "portier : dossier des demandes en 1777" "1777" "$(stat -c %a "$OD2/demandes")"
check "portier : reveil differe journalise" "reveil differe x.service (pj) : memoire basse" "$(jnl)"
# 3b. orange franc : meme chose
memoire 1400000; O2 orchestre --tour
check "orchestre : feu orange sous 10 % de memoire" "feu orange" "$(O2 orchestre)"
check_not "orchestre : orange, la demande n'est pas servie" "start --no-block -- x.service" "$(cat "$TO/sc2.log")"
# 4. retour du vert : l'orchestre sert la demande
memoire 8000000; O2 orchestre --tour; attend2 "start --no-block -- x.service"
check "orchestre : demande servie au retour du vert" "start --no-block -- x.service" "$(cat "$TO/sc2.log")"
check_exit "orchestre : demande servie supprimee" "non" "$([ -f "$OD2/demandes/x.service.json" ] && echo oui || echo non)"
check "orchestre : reveil accorde journalise" "reveil accorde x.service (pj) apres" "$(jnl)"
check "orchestre : le reveil est suivi pour l'apprentissage" '"x.service"' "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("reveils")))' "$OD2/etat.json")"
# 5. demandes hostiles : aucune ne mene a systemctl
: > "$TO/sc2.log"; now=$(date +%s)
printf '{"service":"--now","projet":"p","ts":%s,"rang":"agent"}' "$now" > "$OD2/demandes/evil.json"
printf '{"service":"y.service","projet":"p","ts":%s,"rang":"agent"}' "$now" > "$OD2/demandes/autre.json"
printf '{"service":"bad;z.service","projet":"p","ts":%s,"rang":"agent"}' "$now" > "$OD2/demandes/bad;z.service.json"
printf '{"service":"vieux.service","projet":"p","ts":%s,"rang":"agent"}' "$((now - 9000))" > "$OD2/demandes/vieux.service.json"
O2 orchestre --tour; sleep 0.5
out=$(cat "$TO/sc2.log")
check_not "demande hostile : option deguisee ignoree" "--now" "$out"
check_not "demande hostile : nom invalide ignore" "bad" "$out"
check_not "demande hostile : nom de fichier different ignore" "y.service" "$out"
check_not "demande de plus de 2 h oubliee" "vieux" "$out"
check_exit "demandes hostiles ou perimees supprimees" "0" "$(ls "$OD2/demandes" | wc -l)"
# 5a. revue securite 12/11 : service du souffle.conf mais absent de la liste de root, refuse
: > "$TO/sc2.log"; now=$(date +%s); printf 'z.service\n' > "$TO/autorises"
printf '{"service":"x.service","projet":"pj","racine":"%s","ts":%s,"rang":"agent"}' "$PJ" "$now" > "$OD2/demandes/x.service.json"
O2 orchestre --tour; sleep 0.5
check_not "liste de root : service non liste jamais demarre" "x.service" "$(cat "$TO/sc2.log")"
check "liste de root : refus journalise" "absent de" "$(jnl)"
printf 'x.service\n' > "$TO/autorises"; chmod 666 "$TO/autorises"
printf '{"service":"x.service","projet":"pj","racine":"%s","ts":%s,"rang":"agent"}' "$PJ" "$now" > "$OD2/demandes/x.service.json"
O2 orchestre --tour; sleep 0.5
check_not "liste de root modifiable par tous : ignoree" "x.service" "$(cat "$TO/sc2.log")"
printf 'x.service\nz.service\n' > "$TO/autorises"; chmod 644 "$TO/autorises"; rm -f "$OD2/demandes/"*
# 5b. demandes de session non fiables : service hors souffle.conf, lien symbolique
: > "$TO/sc2.log"; now=$(date +%s)
printf '{"service":"z.service","projet":"pj","racine":"%s","ts":%s,"rang":"agent"}' "$PJ" "$now" > "$OD2/demandes/z.service.json"
printf '{"service":"x.service","projet":"pj","racine":"%s","ts":%s,"rang":"agent"}' "$PJ" "$now" > "$TO/valide.json"
ln -s "$TO/valide.json" "$OD2/demandes/x.service.json"
O2 orchestre --tour; sleep 0.5
check_not "demande hors souffle.conf refusee" "z.service" "$(cat "$TO/sc2.log")"
check "demande refusee journalisee" "demande refusee z.service.json" "$(jnl)"
check_not "demande par lien symbolique refusee" "start --no-block -- x.service" "$(cat "$TO/sc2.log")"
check_exit "demande par lien symbolique supprimee" "0" "$(ls "$OD2/demandes" | wc -l)"
# 6. apprentissage du cout reel, 180 s apres le reveil
python3 - "$OD2/etat.json" <<'PY'
import json, sys
e = json.load(open(sys.argv[1])); e["reveils"]["x.service"]["ts"] -= 200; json.dump(e, open(sys.argv[1], "w"))
PY
memoire 6500000; O2 orchestre --tour
check_exit "apprentissage : premier cout = valeur mesuree brute" "1536000000" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["x.service"])' "$OD2/couts.json")"
python3 - "$OD2/etat.json" <<'PY'
import json, sys
e = json.load(open(sys.argv[1])); e["reveils"] = {"x.service": {"ts": e["ts"] - 200, "avant": e["mesure"]["dispo_o"] + 2**30}}
json.dump(e, open(sys.argv[1], "w"))
PY
O2 orchestre --tour
check_exit "apprentissage : moyenne glissante 0,5 / 0,5" "1304870912" "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["x.service"])' "$OD2/couts.json")"
check "apprentissage : journal du cout appris" "cout appris x.service" "$(jnl)"
# 6b. traces de reveil : une trace invalide est ignoree sans arreter les suivantes
printf 'w.service\ny.service\n' >> "$PJ/.plantrack/souffle.conf"; mkdir -p "$OD2/reveils"
printf '{"ts":"abc","avant":1}' > "$OD2/reveils/w.service.json"
printf '{"ts":%s,"avant":1000}' "$(date +%s)" > "$OD2/reveils/y.service.json"
printf '{"ts":%s,"avant":1000}' "$(date +%s)" > "$OD2/reveils/hors.service.json"
O2 orchestre --tour
out=$(python3 -c 'import json,sys; print(sorted(json.load(open(sys.argv[1]))["reveils"]))' "$OD2/etat.json")
check_exit "trace invalide ignoree, la suivante est prise, la trace hors souffle.conf refusee" "['y.service']" "$out"
check_exit "traces ramassees" "0" "$(ls "$OD2/reveils" | wc -l)"
# 7. menage d'urgence : d'abord un ecran d'admin, puis une pile sans session, jamais une pile gardee
PJ3="$TO/pj3"; mkdir -p "$PJ3/.plantrack"; printf 'garde x.service\n' > "$PJ3/.plantrack/souffle.conf"; touch "$PJ3/.plantrack/battement"
touch -d '2 hours ago' "$PJ/.plantrack/battement"
printf '%s\n%s\n' "$PJ" "$PJ3" > "$TO/reg2"; echo x.service > "$TO/sc2.actifs"; : > "$TO/sc2.log"
printf 'app-studio-1\nweb-1\nsupabase-meta\n' > "$TO/dk2.noms"
memoire 1400000; O2 orchestre --tour
check "urgence : un ecran d'admin est arrete d'abord" "stop app-studio-1" "$(cat "$TO/dk2.log")"
check_not "urgence : jamais de docker rm" " rm " "$(cat "$TO/dk2.log")"
check "urgence : ecran journalise avec sa commande de rallumage" "ecran d'admin app-studio-1 eteint (docker start app-studio-1 pour le rallumer)" "$(jnl)"
check_not "urgence : un seul geste par tour, la pile attend" "stop -- x.service" "$(cat "$TO/sc2.log")"
O2 orchestre --tour; O2 orchestre --tour
check "urgence : le second ecran suit" "stop supabase-meta" "$(cat "$TO/dk2.log")"
check_not "urgence : un service garde par un projet actif n'est pas eteint" "stop -- x.service" "$(cat "$TO/sc2.log")"
echo "$PJ" > "$TO/reg2"; O2 orchestre --tour
check "urgence : la pile sans session est eteinte" "stop -- x.service" "$(cat "$TO/sc2.log")"
check "urgence : pile journalisee" "x.service eteint (pj, aucune session depuis" "$(jnl)"
check_not "urgence : web-1 n'est pas un ecran d'admin" "stop web-1" "$(cat "$TO/dk2.log")"
# 7b. docker stop en echec : pas de 'eteint', pas de nouvel essai, et la pile est quand meme eteinte
touch "$TO/dk2.echec"; echo "$PJ" > "$TO/reg2"; echo x.service > "$TO/sc2.actifs"; : > "$TO/sc2.log"; : > "$TO/dk2.log"
printf 'rebelle-studio-1\n' > "$TO/dk2.noms"
O2 orchestre --tour
check_not "docker stop en echec : pas journalise comme eteint" "rebelle-studio-1 eteint" "$(jnl)"
check "docker stop en echec : l'echec est journalise" "docker stop rebelle-studio-1 a echoue" "$(jnl)"
check "docker stop en echec : la pile est eteinte quand meme" "stop -- x.service" "$(cat "$TO/sc2.log")"
: > "$TO/dk2.log"; O2 orchestre --tour
check_not "docker stop en echec : pas retente avant 1 h" "stop rebelle" "$(cat "$TO/dk2.log")"
rm -f "$TO/dk2.echec"
# 8. pause : une session sans commande gelable n'est jamais choisie
O2 orchestre --tout-reprendre >/dev/null
pn=$("$TO/claude" -c 'sleep 300 & wait' >/dev/null 2>&1 & echo $!)
pg=$(lancer); pk=$(lancer); sleep 0.5
fiche2() { printf '{"sid":"%s","pid":%s,"projet":"p%s","vu":%s,"debut":%s%s}' "$1" "$2" "$1" "$(date +%s)" "$(date +%s)" "$3" > "$OD2/sessions/$1.json"; }
fiche2 sn "$pn" ""; fiche2 sg "$pg" ",\"humain\":$(( $(date +%s) - 1000 ))"; fiche2 sk "$pk" ",\"humain\":$(( $(date +%s) - 1000 ))"
: > "$TO/reg2"; : > "$TO/dk2.noms"
# b58 : rouge par le processeur, memoire normale - une memoire a 3 % declencherait le plafond
# d308 (memoire pleine : pause meme sans commande a geler, voulu), teste a part plus bas.
printf 'some avg10=90.00 avg60=90.00 avg300=0 total=0\nfull avg10=0.00 avg60=0 avg300=0 total=0\n' > "$OP/pressure/cpu"
memoire 8000000; O2 orchestre --tour
cp "$OP/pressure/memory" "$OP/pressure/cpu"
enpause=$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1]))["pauses"]))' "$OD2/etat.json")
check_not "pause : la session sans commande gelable n'est pas choisie" "sn" "$enpause"
check_exit "pause : une session avec commande est mise en pause" "1" "$(echo $enpause | wc -w)"
check_not "pause : plus de pause a 0 processus geles" " 0 processus geles" "$(jnl)"
O2 orchestre --tout-reprendre >/dev/null
kill "$pn" "$pg" "$pk" 2>/dev/null; pkill -CONT -f "sleep 300; true # shell-snapshots" 2>/dev/null; pkill -f "sleep 300; true # shell-snapshots" 2>/dev/null
# 9. episode de surcharge : cause consignee, orange appris
OD2="$TO/etat3"; CG2="$TO/cg3"; mkdir -p "$OD2/sessions" "$CG2/docker-abc123.scope"
echo 104857600 > "$CG2/docker-abc123.scope/memory.current"
memoire 8000000; O2 orchestre --tour
echo 3221225472 > "$CG2/docker-abc123.scope/memory.current"
memoire 500000; O2 orchestre --tour
check "episode : ouvert quand le feu quitte le vert" '"episode"' "$(cat "$OD2/etat.json")"
memoire 8000000; O2 orchestre --tour
check "episode : consigne dans incidents.jsonl avec sa cause" "docker vpn-essai" "$(cat "$OD2/incidents.jsonl" 2>/dev/null)"
check "episode : cause principale journalisee" "surcharge terminee : cause principale docker vpn-essai (+2" "$(jnl)"
check_not "episode : clos au retour du vert" '"episode"' "$(cat "$OD2/etat.json")"
check "orange appris apres un episode sous 5 %" '"orange_dispo": 12' "$(cat "$OD2/reglages.json" 2>/dev/null)"
check "orange appris : journal" "j'apprends : je reagirai plus tot (orange a 12 % de memoire libre)" "$(jnl)"
out=$(env -u ORCH_ORANGE_DISPO PLANTRACK_ORCHESTRE="$OD2" python3 -c 'import importlib.util as u,sys; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_bilan(7))' "$PT")
check "bilan : surcharges, cause la plus frequente et reglage" "1 surcharge(s) cette semaine, cause la plus frequente : docker vpn-essai ; reglage : orange a 12 %" "$out"
# orange a 12 % : 11 % de memoire libre est maintenant orange
check_exit "niveau : le seuil appris s'applique" "orange" "$(env -u ORCH_ORANGE_DISPO PLANTRACK_ORCHESTRE="$OD2" python3 -c 'import importlib.util as u,sys,json; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_niveau({"dispo":11}))' "$PT")"

# Etape 1 de la piste A (d266) : le guichet kvm-lourd obeit au feu, l'orchestre seule voix
KV="$(dirname "$PT")/../../deploiement/charge/kvm-lourd"; TK="$TMP/guichet"; mkdir -p "$TK"
feu_k() { printf '{"feu":"%s","ts":%s}' "$1" "$(date +%s)" > "$TK/etat.json"; }
retenu() { PLANTRACK_CAPACITE="$TK/cap.conf" python3 -c '
import importlib.machinery as m, importlib.util as u, dataclasses, sys
l=m.SourceFileLoader("kvm", sys.argv[1]); sp=u.spec_from_loader("kvm", l); k=u.module_from_spec(sp); sys.modules["kvm"]=k; l.exec_module(k)
kw={f.name: None for f in dataclasses.fields(k.Entree)}; kw.update(qui=sys.argv[3], estimation=int(sys.argv[4])*2**20)
print(k.retenu_par_orchestre(k.Entree(**kw), sys.argv[2]))' "$KV" "$TK/etat.json" "$1" "$2"; }
: > "$TK/cap.conf"
feu_k rouge
check "guichet : au rouge la tache agent attend" "True" "$(retenu agent 300)"
check "guichet : au rouge l'humain passe" "False" "$(retenu humain 3000)"
feu_k orange
check "guichet : a l'orange la petite tache agent part" "False" "$(retenu agent 300)"
check "guichet : a l'orange la grosse tache agent attend" "True" "$(retenu agent 3000)"
feu_k vert
check "guichet : au vert tout part" "False" "$(retenu fond 3000)"
echo GUICHET_AGENT=0 > "$TK/cap.conf"; feu_k rouge
check "guichet : interrupteur a 0 = ancien comportement" "False" "$(retenu agent 300)"
printf '{"feu":"rouge","ts":%s}' "$(( $(date +%s) - 300 ))" > "$TK/etat.json"; : > "$TK/cap.conf"
check "guichet : feu perime = fail-open" "False" "$(retenu agent 300)"
# b56 : file morte interdite (anti-famine), steal hors CPU libre, attendeur gele ignore
KF="$TK/famine"; mkdir -p "$KF"; printf 'MemTotal: 16000000 kB\nMemAvailable: 12000000 kB\n' > "$KF/meminfo"
printf 'cpu  0 0 0 0 0 0 0 0 0 0\n' > "$KF/stat"
feu_k rouge
famine() { PLANTRACK_CAPACITE="$TK/cap.conf" PLANTRACK_ORCHESTRE="$TK" KVM_LOURD_ETAT="$KF/etat" KVM_LOURD_MEMINFO="$KF/meminfo" KVM_LOURD_STAT="$KF/stat" KVM_LOURD_POLL=0.1 KVM_LOURD_FAMINE="$1" KVM_LOURD_SANS_SYSTEMD=1 timeout 20 python3 -c '
import importlib.machinery as m, importlib.util as u, sys, os, time
l=m.SourceFileLoader("kvm", sys.argv[1]); sp=u.spec_from_loader("kvm", l); k=u.module_from_spec(sp); sys.modules["kvm"]=k; l.exec_module(k)
cfg=k.Config.depuis_env(); f=k.File(cfg.etat)
moi=k.Entree(id="1", pid=os.getpid(), debut_pid=k.debut_processus(os.getpid()), qui="agent", type="tests", projet="x", estimation=2**30, inscrit_le=time.time())
with f: f.ecrire(moi)
print(k.attendre(cfg, f, moi, float(sys.argv[2]), []))' "$KV" "$2"; }
check "famine : au rouge, file vide, la tete part apres le delai" "None" "$(famine 1 10)"
check "famine : desactivee (0), la tache attend jusqu'a l'abandon" "75" "$(famine 0 2)"
check "cpu : le temps vole par l'hebergeur n'est pas compte" "50.0" "$(python3 -c '
import importlib.machinery as m, importlib.util as u, sys, pathlib
l=m.SourceFileLoader("kvm", sys.argv[1]); sp=u.spec_from_loader("kvm", l); k=u.module_from_spec(sp); sys.modules["kvm"]=k; l.exec_module(k)
p=pathlib.Path(sys.argv[2]); p.write_text("cpu  0 0 0 0 0 0 0 0 0 0\n"); a=k.cpu_compteurs(p)
p.write_text("cpu  50 0 0 50 0 0 0 100 0 0\n"); print(k.cpu_libre(a, k.cpu_compteurs(p)))' "$KV" "$KF/stat2")"
# d358 : une tache agent relancable cede sa place a une tache humaine qui attend (une fois).
# Sans systemd seul l'enfant direct est arrete : d'ou le exec (en vrai, le scope arrete tout).
cede() { python3 -c '
import importlib.machinery as m, importlib.util as u, sys, os, time
l=m.SourceFileLoader("kvm", sys.argv[1]); sp=u.spec_from_loader("kvm", l); k=u.module_from_spec(sp); sys.modules["kvm"]=k; l.exec_module(k)
R=k.Config.relancables; t=time.time(); p=os.getpid(); d=k.debut_processus(p)
E=lambda i,qui,etat,typ="gradle",ins=t-60,cede=0,dem=0: k.Entree(id=i,pid=p,debut_pid=d,qui=qui,type=typ,projet="x",estimation=1,inscrit_le=ins,etat=etat,cede=cede,demarre_le=dem)
h=E("h","humain","attente"); a=E("a","agent","en_cours",dem=t-30)
r=[k.doit_ceder(a,[a,h],t,15,R), k.doit_ceder(E("a","agent","en_cours",cede=1),[h],t,15,R),
   k.doit_ceder(E("a","agent","en_cours",typ="voix"),[h],t,15,R),
   k.doit_ceder(a,[a,E("h","humain","attente",ins=t-5)],t,15,R),
   k.doit_ceder(a,[a,E("b","agent","en_cours",dem=t-1),h],t,15,R), k.doit_ceder(a,[a,h],t,0,R)]
print(" ".join(map(str,r)))' "$KV"; }
check "cession : agent cede ; deja cede, voix, humain trop recent, pas la derniere partie, desactive = non" "True False False False False False" "$(cede)"
KC="$KF/cession"; mkdir -p "$KC"
kc() { KVM_LOURD_ETAT="$KC" KVM_LOURD_MEMINFO="$KF/meminfo" KVM_LOURD_STAT="$KF/stat" KVM_LOURD_POLL=0.2 KVM_LOURD_CESSION=1 KVM_LOURD_SANS_SYSTEMD=1 KVM_LOURD_BULLE=0 PLANTRACK_ORCHESTRE="$TMP/absent" timeout 40 python3 "$KV" run "$@"; }
feu_k vert
( kc --qui=agent --type=gradle --projet=x -- sh -c "echo agent >> $KC/trace; exec sleep 8" >/dev/null 2>"$KC/agent.err"; echo "agent:$?" >> "$KC/trace" ) &
AG=$!; sleep 1.5
kc --qui=humain --type=gradle --projet=x -- sh -c "echo humain >> $KC/trace" >/dev/null 2>&1
wait $AG
check "cession : l'agent part, cede, l'humain passe, l'agent repart et finit" "agent humain agent agent:0" "$(tr '\n' ' ' < "$KC/trace" | sed 's/ $//')"
check "cession : l'agent est prevenu" "lui cede la place" "$(cat "$KC/agent.err")"
check "cession : le journal la note" "cede x/gradle" "$(cat "$KC/journal.log")"
mp() { ORCH_ORANGE_DISPO=12 python3 -c 'import importlib.util as u,sys,json; a=json.loads(sys.argv[2]); sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); print(m.orch_memoire_pleine(a))' "$PT" "$1"; }
check "d308 : RAM basse et secours plein = memoire pleine" "True" "$(mp '{"dispo":10,"swap":100}')"
check "d308 : pression memoire forte = memoire pleine" "True" "$(mp '{"dispo":40,"swap":0,"psi_memory_full_60":20}')"
check "d308 : processeur charge seul = pas de plafond" "False" "$(mp '{"dispo":40,"swap":100,"psi_cpu_some_60":90}')"
printf 'import time\ntime.sleep(5)\n' > "$KF/kvm-lourd"
check "gel : un kvm-lourd run sans enfant est un attendeur" "True False False" "$(python3 -c '
import importlib.util as u, sys, subprocess, time
pt, faux = sys.argv[1], sys.argv[2]
sp=u.spec_from_file_location("pt",pt); mo=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(mo)
p=subprocess.Popen([sys.executable, faux, "run", "--qui=agent"]); q=subprocess.Popen(["sleep","5"]); time.sleep(0.3)
print(mo.orch_attend_file(p.pid, {}), mo.orch_attend_file(p.pid, {p.pid:[1]}), mo.orch_attend_file(q.pid, {})); p.kill(); q.kill()' "$PT" "$KF/kvm-lourd")"
OD3="$TMP/orch3"; mkdir -p "$OD3"
printf '#!/bin/sh\necho "$@" >> %s/bulles\n' "$OD3" > "$OD3/alerte"; chmod +x "$OD3/alerte"
P3() { PLANTRACK_ORCHESTRE="$OD3" ORCH_ALERTE="$OD3/alerte" DISQUE_ALERTE_PCT=0 python3 -c 'import importlib.util as u,sys,time; sp=u.spec_from_file_location("pt",sys.argv[1]); m=u.module_from_spec(sp); sys.argv=["pt"]; sp.loader.exec_module(m); e={}; m.orch_pannes(e,time.time()); m.orch_pannes(e,time.time()); time.sleep(0.5)' "$PT"; }
P3
check "pannes : disque plein = une bulle" "disque du serveur est plein" "$(cat "$OD3/bulles" 2>/dev/null)"
check_exit "pannes : la meme panne ne se redit pas" 1 "$(grep -c disque "$OD3/bulles" 2>/dev/null)"

# Reunion de la semaine (d354 bcc) : ouvrir, noter, decider, clore
out=$(python3 "$PT" reunion ouvrir 2>&1)
check "reunion : ouvrir donne un id et l'ordre du jour" "ouverte. Ordre du jour" "$out"
RID=$(printf '%s' "$out" | grep -oE 'reunion r[0-9]+' | head -1 | cut -d' ' -f2)
python3 "$PT" reunion ouvrir >/dev/null 2>&1; rc=$?
check_exit "reunion : une seconde ouverture est refusee" 1 "$rc"
check "reunion : le resume rappelle la reunion ouverte" "REUNION DE LA SEMAINE $RID OUVERTE" "$(ctx startup)"
python3 "$PT" reunion note bidon "x" >/dev/null 2>&1; rc=$?
check_exit "reunion : rubrique inconnue refusee" 1 "$rc"
python3 "$PT" reunion note versions "$RID" >/dev/null 2>&1; rc=$?
check_exit "reunion : un identifiant n'est pas une note" 1 "$rc"
check "reunion : note de versions" "$RID / versions" "$(python3 "$PT" reunion note versions "next 15.2 -> 15.3 dispo" 2>&1)"
check "reunion : a-trancher rappelle la carte" "part en carte" "$(python3 "$PT" reunion note a-trancher "montee majeure de Next" 2>&1)"
out=$(python3 "$PT" reunion decide "passer next en 15.3" 2>&1)
check "reunion : decide acte une vraie decision" "actee (reunion $RID)" "$out"
check "reunion : la decision est dans la fiche" "Reunion $RID du" "$(python3 "$PT" decisions 2>&1)"
out=$(python3 "$PT" reunion clore "rien de bloquant" 2>&1)
check "reunion : clore rend le compte rendu" "En bref : rien de bloquant" "$out"
check "reunion : le compte rendu liste la decision" "passer next en 15.3" "$out"
check "reunion : rubrique vide dite rien" "Mises a jour faites : rien" "$out"
check_not "reunion : plus de rappel une fois close" "OUVERTE depuis" "$(ctx startup)"
check "reunion : la fiche cite la derniere reunion" "DERNIERE REUNION DE LA SEMAINE : $RID" "$(python3 "$PT" status 2>&1)"
check "reunion : liste" "close" "$(python3 "$PT" reunion liste 2>&1)"
python3 "$PT" reunion clore >/dev/null 2>&1; rc=$?
check_exit "reunion : clore sans reunion ouverte refuse" 1 "$rc"

echo
[ "$fail" = 0 ] && echo "TOUS LES TESTS PASSENT" || { echo "DES TESTS ECHOUENT"; exit 1; }
