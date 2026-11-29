/* CHECKER, fichier du moteur PlanTrack, remplacé à chaque mise à jour. Ne pas modifier : les réglages du site vivent dans lib/guide/ (hors de moteur/). */
/* ==============================================================================
 * Guide de test intégré — progression PURE + persistance (localStorage).
 * Porté de Prolearn (`app/lib/guide/guide-progress.ts`). Séparé du composant : la reprise
 * « là où elle s'est arrêtée » est la partie où une erreur silencieuse coûte le plus
 * (repartir au milieu d'une autre visite).
 *
 * Adaptation MiamBoost : `lireVerdictConsigne`/`ecrireVerdictConsigne` de Prolearn (qui
 * dédupliquaient les écritures d'un verdict CÔTÉ SERVEUR) n'ont pas d'équivalent ici — voir
 * l'en-tête de `src/components/guide/GuideDeTest.tsx` : le socle de ce lot n'écrit pas
 * automatiquement dans `.planning/retours-tests.md`, donc rien à dédupliquer.
 *
 * ⚠️ Round de correction 2 (tâche 11) — même CLASSE de défaut que `sessionStorage`
 * (`src/lib/guide/guide-visite.ts`, `accederSessionStorage`), découvert en le corrigeant :
 * `window.localStorage` est un GETTER qui peut lui-même lever (origine opaque, blocage des
 * données de site), AVANT même d'entrer dans une fonction qui reçoit le stockage en
 * PARAMÈTRE. `GuideDeTest.tsx` appelait `chargerProgression(scenario.id, window.localStorage,
 * …)` et `sauverProgression(p, window.localStorage)` directement — l'accès n'était protégé
 * par AUCUN `try/catch`, contrairement à l'usage (`storage.getItem(...)`) déjà gardé à
 * l'intérieur de ces deux fonctions. `chargerProgression` et `sauverProgression` acceptent
 * désormais un `Storage | null` et se comportent, sur `null`, exactement comme sur un stockage
 * vide ou indisponible : le guide reste UTILISABLE, seule la reprise entre les pages est perdue.
 *
 * ⚠️ Round de correction 3 — deux affirmations de ce bloc étaient trop larges, et une
 * affirmation trop large est le mode d'échec « rassure à tort » que ce dépôt combat :
 *
 * 1. « le SEUL point du dépôt qui touche `window.localStorage` » était vrai de la FORME
 *    préfixée, faux de l'accès lui-même : `src/app/layout.tsx` (script `antiFlash`) et
 *    `src/components/theme/ThemeToggle.tsx` touchent le global `localStorage`, qui est le
 *    MÊME getter. Le second n'était pas gardé — corrigé au round 3.
 * 2. « MÊME défaut critique » confondait la classe et le rayon d'action. Le défaut du round 1
 *    vivait dans `GuideDeTestLazy`, importé STATIQUEMENT par `(site)/layout.tsx` : il
 *    atteignait tous les convives de `/menu`. Celui du round 2 vit dans `GuideDeTest`, chargé
 *    par `dynamic()` seulement après un `?guide=<id>` valide : il ne pouvait atteindre qu'un
 *    testeur. Même classe, gravité moindre — le correctif reste juste, sa justification était
 *    trop large.
 *
 * La classe, elle, est désormais fermée par une vérification et non par une promesse :
 * `npm run test:acces-stockage` (`tests/guide/acces-stockage.test.ts`) parcourt l'AST de tout
 * `src/` et rougit sur tout accès à `localStorage`/`sessionStorage` hors d'un bloc `try`.
 * ============================================================================== */

import type { GuideProgress, StepVerdict } from "./types";
import type { VerdictStocke } from "./guide-etat";
import { estRepondu } from "./guide-verdict";

/** Interface minimale d'un stockage — injectable pour les tests. `removeItem` depuis le
 *  05/08 (« un guide validé s'efface », ci-dessous) : sans lui, une progression terminée ne
 *  pouvait que rester, ou être écrasée par une progression vide — ce qui n'est pas la même
 *  chose (un `{}` persisté ressemble à une visite commencée). */
export type Storage = {
  getItem: (k: string) => string | null;
  setItem: (k: string, v: string) => void;
  removeItem: (k: string) => void;
};

/**
 * Accède à `window.localStorage` sans jamais lever — même motif que
 * `accederSessionStorage()` (`guide-visite.ts`) : le GETTER peut lever un `SecurityError`
 * (iframe `sandbox` sans `allow-same-origin`, blocage des données de site) avant même
 * d'atteindre `chargerProgression`/`sauverProgression`. `GuideDeTest.tsx` ne référence plus
 * `localStorage` directement — il passe toujours par cette fonction. C'est la porte du GUIDE ;
 * `ThemeToggle.tsx` et le script `antiFlash` de `layout.tsx` gardent leur propre accès sur
 * place. Motif, corrigé au round 4 pour ne pas surévaluer l'enjeu : pour `antiFlash` c'est
 * imparable (une chaîne injectée avant l'hydratation ne peut importer aucun module) ; pour
 * `ThemeToggle` c'est un choix de sobriété, pas une nécessité — ce module ne pèse que son
 * texte, l'essentiel du poids que la tâche 11 tient hors du bundle des convives étant le chunk
 * de 42 Ko de `GuideDeTest.tsx`.
 *
 * ⚠️ La garde de comportement (`test:guide-visite`, qui exerce un vrai getter qui lève) ne
 * couvre QUE les deux portes du guide. `ThemeToggle.tsx` n'est couvert que par la FORME
 * (`test:acces-stockage` : son accès est dans un `try`). Dette assumée et écrite plutôt que
 * sous-entendue.
 */
export function accederLocalStorage(): Storage | null {
  try {
    return window.localStorage;
  } catch {
    return null;
  }
}

const cle = (scenarioId: string) => `mdj_guide_${scenarioId}`;

/** Progression neuve. */
export function vide(scenarioId: string): GuideProgress {
  return { scenarioId, index: 0, verdicts: {} };
}

/** Étape suivante, bornée à la dernière : au-delà, la bulle s'ancrerait sur du vide. */
export function avancer(p: GuideProgress, total: number): GuideProgress {
  return { ...p, index: Math.min(p.index + 1, Math.max(0, total - 1)) };
}

/** Étape précédente, bornée à la première. */
export function reculer(p: GuideProgress): GuideProgress {
  return { ...p, index: Math.max(0, p.index - 1) };
}

/** Verdict de Mariella sur une étape (réversible : elle peut se raviser). */
export function verdict(p: GuideProgress, stepId: string, v: StepVerdict): GuideProgress {
  return { ...p, verdicts: { ...p.verdicts, [stepId]: v }, quand: { ...p.quand, [stepId]: new Date().toISOString() } };
}

/** Motif d'un "ko" (champ libre, GuideDeTest.tsx) — distinct du verdict lui-même : une
 *  étape peut avoir un verdict sans motif (elle n'a pas détaillé), jamais l'inverse en
 *  pratique, mais rien ici ne l'impose. */
export function noterMotif(p: GuideProgress, stepId: string, motif: string): GuideProgress {
  return { ...p, motifs: { ...p.motifs, [stepId]: motif } };
}

/** Marque le geste d'une étape comme joué — sert à `GuideDeTest.tsx` pour ne le jouer
 *  qu'une fois (un retour arrière, ou le bilan qui saute à un point, ne doit pas le
 *  rejouer). Idempotent : rejouer `marquerJoue` sur une étape déjà marquée ne change rien. */
export function marquerJoue(p: GuideProgress, stepId: string): GuideProgress {
  if (p.joues?.includes(stepId)) return p;
  return { ...p, joues: [...(p.joues ?? []), stepId] };
}

/** Rend des étapes « pas encore jouées » : leur geste repartira tout seul à la prochaine
 *  entrée (15/11, demande s69 : un geste raté avant « M'emmener au bon endroit » doit
 *  repartir à l'arrivée, et « Préparer ce point » rejoue le point précédent). */
export function oublierJoue(p: GuideProgress, stepIds: readonly string[]): GuideProgress {
  if (!p.joues?.some((j) => stepIds.includes(j))) return p;
  return { ...p, joues: p.joues.filter((j) => !stepIds.includes(j)) };
}

export function sauverProgression(p: GuideProgress, storage: Storage | null): void {
  if (!storage) return;
  try {
    storage.setItem(cle(p.scenarioId), JSON.stringify(p));
  } catch {
    // Stockage indisponible (navigation privée, quota, ou ACCÈS déjà refusé — cf.
    // `accederLocalStorage`) : la visite reste utilisable, seule la reprise est perdue.
    // Ne jamais faire tomber la page pour ça.
  }
}

/**
 * Efface la progression d'UN scénario — « un guide validé s'efface » (demande de Mariella du
 * 05/08). Appelé à la clôture du bilan, jamais en cours de visite : c'est la fin du parcours
 * qui vaut sa validation (décision du 25/07, déjà portée par la bascule automatique sur le
 * bilan), et une progression effacée avant la fin lui ferait perdre des réponses déjà données.
 */
export function oublierProgression(scenarioId: string, storage: Storage | null): void {
  if (!storage) return;
  try {
    storage.removeItem(cle(scenarioId));
  } catch {
    // Même repli que `sauverProgression` : jamais faire tomber la page pour un stockage
    // indisponible. Une progression qui survit à un effacement raté se rejoue au pire.
  }
}

/**
 * Efface TOUTES les progressions connues — demande de Mariella du 05/08 : « il faut reset tous
 * les guides car j'ai tout vu sauf ceux que je suis censée découvrir ici ».
 *
 * Prend la liste des identifiants en PARAMÈTRE plutôt que d'énumérer le stockage
 * (`storage.length`/`storage.key(i)`) : ce module resterait sinon dépendant d'une surface de
 * `Storage` que les doubles des tests n'implémentent pas, et une énumération verrait des clés
 * qui ne lui appartiennent pas. L'appelant passe `Object.keys(SCENARIOS)` — le catalogue est la
 * seule liste qui fasse autorité, jamais une seconde recopiée ici.
 */
export function oublierToutesLesProgressions(storage: Storage | null, scenarioIds: readonly string[]): void {
  for (const id of scenarioIds) oublierProgression(id, storage);
}

/**
 * Relit la progression du scénario demandé.
 *
 * Toute anomalie ramène à une progression NEUVE plutôt qu'à une exception ou à un état
 * douteux : stockage d'un **autre** scénario (sinon Mariella démarrerait au milieu d'une
 * visite sans rapport), JSON illisible, champs absents, index aberrant.
 *
 * `etapesIds` (les identifiants du scénario COURANT, dans l'ordre) borne l'index relu : sans
 * ça, un scénario raccourci depuis la dernière visite (ou un stockage corrompu à la main)
 * laisserait un `index` trop grand survivre dans `GuideProgress`. `Visite` borne déjà l'ÉTAPE
 * AFFICHÉE (`scenario.etapes[Math.min(prog.index, …)]`), mais pas le compteur « n/total » ni
 * l'activation de ←/→, qui lisent `prog.index` brut — d'où le borner ICI, à la source.
 *
 * 🔴 **Et il repositionne l'index sur le premier point SANS RÉPONSE** (05/08). Défaut mesuré :
 * un scénario qui GAGNE des étapes (les deux points « marche arrière » ajoutés à `commandes`)
 * rouvrait à l'index persisté — au milieu de points déjà répondus — et les nouveaux points ne
 * lui étaient jamais présentés : « j'ai pas les nouveaux points du guide ». L'index seul ne
 * peut pas dire où reprendre quand la liste a bougé sous lui ; les VERDICTS, eux, sont ancrés
 * aux identifiants d'étape et restent justes quoi qu'il arrive à l'ordre. Reprendre au premier
 * point sans verdict, c'est reprendre là où il reste quelque chose à faire — la définition
 * utile de « là où elle s'est arrêtée ». Un scénario entièrement répondu ne bouge pas : son
 * index reste, et `Visite` bascule de toute façon sur le bilan.
 */
export function chargerProgression(
  scenarioId: string,
  storage: Storage | null,
  etapesIds: readonly string[],
): GuideProgress {
  const total = etapesIds.length;
  const bornerIndex = (i: number) => Math.max(0, Math.min(i, Math.max(0, total - 1)));

  if (!storage) return vide(scenarioId);

  let brut: string | null = null;
  try {
    brut = storage.getItem(cle(scenarioId));
  } catch {
    return vide(scenarioId);
  }
  if (!brut) return vide(scenarioId);

  let o: unknown;
  try {
    o = JSON.parse(brut);
  } catch {
    return vide(scenarioId);
  }
  if (!o || typeof o !== "object") return vide(scenarioId);

  const p = o as Partial<GuideProgress>;
  if (p.scenarioId !== scenarioId) return vide(scenarioId);

  const index = bornerIndex(Number.isInteger(p.index) && (p.index as number) >= 0 ? (p.index as number) : 0);
  const verdicts = p.verdicts && typeof p.verdicts === "object" ? p.verdicts : {};
  // `motifs`/`joues` sont ARRIVÉS après les progressions déjà persistées (geste + motif de
  // ko) : une progression ancienne n'a ni l'un ni l'autre, et doit rester chargeable. Même
  // tolérance que `verdicts` ci-dessus — un champ du mauvais type retombe sur l'état vide
  // plutôt que de propager une forme suspecte.
  const motifs = p.motifs && typeof p.motifs === "object" ? p.motifs : {};
  const joues = Array.isArray(p.joues) ? p.joues.filter((j): j is string => typeof j === "string") : [];

  // Reprise au premier point SANS réponse (cf. bloc ci-dessus) — seulement si le point relu en
  // a déjà une : sinon on respecte l'index persisté, y compris quand elle est revenue en
  // arrière pour revoir un point qu'elle n'a pas encore tranché.
  const reprise = premierSansReponseOuIndex(etapesIds, verdicts, index);

  const quand: Record<string, string> = {};
  if (p.quand && typeof p.quand === "object") {
    for (const [k, v] of Object.entries(p.quand)) if (typeof v === "string") quand[k] = v;
  }

  return { scenarioId, index: reprise, verdicts, motifs, joues, quand };
}

/** Index où reprendre : le premier point SANS réponse si le point actuellement pointé en a
 *  déjà une, sinon l'index tel quel (elle est peut-être revenue en arrière sur un point
 *  qu'elle n'a pas encore tranché — on ne l'en déloge pas). Factorisé entre
 *  `chargerProgression` (localStorage) et `progressionDepuisServeur` (ci-dessous) : même
 *  règle de reprise, quelle que soit la SOURCE des verdicts. */
function premierSansReponseOuIndex(
  etapesIds: readonly string[], verdicts: Record<string, StepVerdict>, index: number,
): number {
  const idCourant: string | undefined = etapesIds[index];
  const premierSansReponse = etapesIds.findIndex((id) => !estRepondu(verdicts[id]));
  return idCourant && estRepondu(verdicts[idCourant]) && premierSansReponse !== -1 ? premierSansReponse : index;
}

/* ------------------------------------------------------------------------------------------
 * Guide ACTIF (lanceur bas-droite, d138) — quel scénario est ouvert dans la carte, PARMI
 * ceux proposés par le panneau. `sessionStorage`, PAS `localStorage` : fermer l'onglet remet
 * le lanceur à zéro (elle re-choisit dans la liste à la prochaine page), alors que la
 * PROGRESSION d'un scénario (ci-dessus) survit, elle, à la fermeture de l'onglet.
 * ------------------------------------------------------------------------------------------ */

const CLE_ACTIF = "mdj_guide_actif";

/**
 * Id du scénario actif, ou `null` si aucun / stockage indisponible / id forgé.
 *
 * `estIdConnu` est la garde de clé forgée — l'appelant passe `(id) => getScenario(id) !==
 * null` (`guide-visite.ts`, même garde `hasOwnProperty.call` que partout ailleurs dans ce
 * module) : un id qui ne résout à AUCUN scénario du catalogue courant (forgé, ou scénario
 * retiré depuis) n'est jamais rendu actif — le lanceur retombe alors sur sa liste.
 */
export function lireGuideActif(storage: Storage | null, estIdConnu: (id: string) => boolean): string | null {
  if (!storage) return null;
  try {
    const id = storage.getItem(CLE_ACTIF);
    return id && estIdConnu(id) ? id : null;
  } catch {
    return null;
  }
}

/** Rend CE scénario actif — appelé quand elle choisit « Commencer »/« Reprendre » dans le
 *  panneau du lanceur. */
export function ecrireGuideActif(storage: Storage | null, scenarioId: string): void {
  if (!storage) return;
  try {
    storage.setItem(CLE_ACTIF, scenarioId);
  } catch {
    // Jamais fatal — au pire le lanceur réaffiche la liste à la prochaine page plutôt que de
    // rouvrir directement ce scénario.
  }
}

/** Efface le guide actif — « Fermer sans effacer » (d133) et « Terminer » (une fois consigné)
 *  y ramènent : la PROGRESSION du scénario, elle, n'est pas touchée par cette fonction. */
export function effacerGuideActif(storage: Storage | null): void {
  if (!storage) return;
  try {
    storage.removeItem(CLE_ACTIF);
  } catch {
    // Même repli que le reste de ce module.
  }
}

/**
 * `true` si l'état SERVEUR (`etatGuides()`, `guide-actions.ts`) porte STRICTEMENT plus de
 * verdicts que la progression locale — seul critère de préséance (d138 : « la progression
 * serveur prime sur le localStorage si elle contient plus de verdicts »), jamais la date ni
 * l'ordre d'écriture : un simple décompte, le même esprit que `faitsPour` (`guide-etat.ts`).
 */
export function serveurPrime(
  local: GuideProgress, verdictsServeur: Record<string, unknown> | undefined, etapesIds?: readonly string[],
): boolean {
  if (!verdictsServeur) return false;
  // `etapesIds` fourni : on ne compte que les points qui existent encore dans le scénario, des
  // deux côtés (des ids d'étapes retirées gonflaient le local et le faisaient gagner à tort).
  const compte = (o: Record<string, unknown>) =>
    etapesIds ? etapesIds.filter((id) => Object.prototype.hasOwnProperty.call(o, id)).length : Object.keys(o).length;
  return compte(verdictsServeur) > compte(local.verdicts);
}

/**
 * Construit une `GuideProgress` à partir de l'état SERVEUR — utilisée uniquement quand
 * `serveurPrime` est vrai. Index posé par la MÊME règle de reprise que `chargerProgression`
 * (premier point sans réponse). `joues` repart vide : le geste automatique d'un point déjà
 * jugé côté serveur n'a aucune raison d'être rejoué, mais ce module ne sait pas lequel l'a
 * déjà été sur CET appareil — `GuideDeTest.tsx` le marquera à la volée si besoin, comme pour
 * toute étape qu'on retraverse.
 */
export function progressionDepuisServeur(
  scenarioId: string,
  verdictsServeur: Record<string, VerdictStocke>,
  etapesIds: readonly string[],
  joues: readonly string[] = [],
): GuideProgress {
  const verdicts: Record<string, StepVerdict> = {};
  const motifs: Record<string, string> = {};
  const quand: Record<string, string> = {};
  for (const id of etapesIds) {
    const v = verdictsServeur[id];
    if (!v) continue;
    verdicts[id] = v.v;
    if (v.a) quand[id] = v.a;
    if (v.note) motifs[id] = v.note;
  }
  const index = premierSansReponseOuIndex(etapesIds, verdicts, 0);
  return { scenarioId, index, verdicts, motifs, joues: [...joues], quand };
}

/**
 * Réconciliation de la progression locale avec le registre serveur (Checker v2, d241), à CHAQUE
 * lecture serveur. Le serveur ne fait foi que par une marque EXPLICITE : quand la session corrige
 * un point (`plantrack checker corrige`), le registre porte `corriges[point]` (horodatage). Un
 * verdict local n'est écarté (avec son motif, son geste redevient à jouer) que si ce point a une
 * marque ET que le verdict local est plus ancien (ou sans horodatage). Sans marque, le local est
 * gardé : un verdict noté puis pas encore envoyé (page rechargée, envoi raté) n'est jamais perdu.
 * Un verdict posé APRÈS la marque est gardé. Ensuite la fusion point par point (d314, `fusionnerParPoint`).
 */
export function reconcilierAvecServeur(
  local: GuideProgress,
  verdictsServeur: Record<string, VerdictStocke> | undefined,
  etapesIds: readonly string[],
  corriges?: Record<string, string>,
): GuideProgress {
  let p = local;
  const retires = etapesIds.filter((id) => {
    if (!corriges || !Object.prototype.hasOwnProperty.call(corriges, id)) return false;
    if (!Object.prototype.hasOwnProperty.call(local.verdicts, id)) return false;
    const pose = local.quand?.[id];
    return !pose || pose < corriges[id];
  });
  if (retires.length > 0) {
    const verdicts = { ...local.verdicts };
    const motifs = { ...(local.motifs ?? {}) };
    const quand = { ...(local.quand ?? {}) };
    for (const id of retires) {
      delete verdicts[id];
      delete motifs[id];
      delete quand[id];
    }
    const joues = (local.joues ?? []).filter((id) => !retires.includes(id));
    const premier = etapesIds.findIndex((id) => !estRepondu(verdicts[id]));
    p = { scenarioId: local.scenarioId, index: premier >= 0 ? premier : local.index, verdicts, motifs, joues, quand };
  }

  if (!verdictsServeur) return p;
  return fusionnerParPoint(p, verdictsServeur, etapesIds);
}

/**
 * d314 (remplace la règle d138 « le serveur prime s'il a strictement plus de verdicts ») :
 * fusion POINT PAR POINT, la réponse la plus RÉCENTE gagne, qu'elle vienne de ce poste ou d'un
 * autre appareil (téléphone). Un point jugé seulement d'un côté est pris de ce côté (un verdict
 * local pas encore envoyé n'est jamais perdu). Un verdict local sans horodatage (progression
 * d'avant ce champ) passe pour plus ancien que le serveur, qui en porte toujours un.
 * L'index reprend au premier point sans réponse si le point pointé est déjà répondu.
 * Les gestes déjà joués sur ce poste le restent (sinon un geste « aller » rejoué = boucle).
 */
export function fusionnerParPoint(
  local: GuideProgress,
  verdictsServeur: Record<string, VerdictStocke>,
  etapesIds: readonly string[],
): GuideProgress {
  const verdicts = { ...local.verdicts };
  const motifs = { ...(local.motifs ?? {}) };
  const quand = { ...(local.quand ?? {}) };
  let change = false;
  for (const id of etapesIds) {
    if (!Object.prototype.hasOwnProperty.call(verdictsServeur, id)) continue;
    const s = verdictsServeur[id];
    if (!s || (s.v !== "ok" && s.v !== "ko" && s.v !== "bloque")) continue;
    const aLocal = Object.prototype.hasOwnProperty.call(local.verdicts, id);
    const poseLocal = local.quand?.[id] ?? "";
    if (aLocal && poseLocal >= (s.a ?? "")) continue;
    if (aLocal && verdicts[id] === s.v && (motifs[id] ?? "") === (s.note ?? "")) continue;
    verdicts[id] = s.v;
    if (s.note) motifs[id] = s.note; else delete motifs[id];
    if (s.a) quand[id] = s.a;
    change = true;
  }
  if (!change) return local;
  // Des ids d'étapes retirées du scénario ne survivent pas à une fusion.
  for (const id of Object.keys(verdicts)) if (!etapesIds.includes(id)) { delete verdicts[id]; delete motifs[id]; delete quand[id]; }
  return {
    ...local,
    index: premierSansReponseOuIndex(etapesIds, verdicts, Math.min(local.index, Math.max(0, etapesIds.length - 1))),
    verdicts, motifs, quand,
    joues: (local.joues ?? []).filter((id) => etapesIds.includes(id)),
  };
}

/** d314 : « tu en es où » à la réouverture d'un guide : nombre de points jugés (ok/ko), point
 *  où l'on reprend (1-basé) et date du dernier verdict (ISO), ou `null` si rien n'est jugé. */
export function resumeReprise(
  p: GuideProgress, etapesIds: readonly string[],
): { point: number; faits: number; total: number; dernier: string | null } | null {
  const touches = etapesIds.filter((id) => Object.prototype.hasOwnProperty.call(p.verdicts, id));
  if (touches.length === 0) return null;
  const faits = etapesIds.filter((id) => estRepondu(p.verdicts[id])).length;
  let dernier: string | null = null;
  for (const id of touches) {
    const q = p.quand?.[id];
    if (q && (!dernier || q > dernier)) dernier = q;
  }
  return { point: Math.min(p.index, etapesIds.length - 1) + 1, faits, total: etapesIds.length, dernier };
}

/** d314 : phrase du bandeau de reprise, ex. « Tu en es au point 4 sur 9 - 3 faits, dernier le
 *  29/11 à 19h05 ». Heure locale de l'appareil. */
export function texteReprise(r: { point: number; faits: number; total: number; dernier: string | null }): string {
  const faits = r.faits === 0 ? "aucun fait" : r.faits === 1 ? "1 fait" : `${r.faits} faits`;
  let quand = "";
  const d = r.dernier ? new Date(r.dernier) : null;
  if (d && !Number.isNaN(d.getTime())) {
    const z = (n: number) => String(n).padStart(2, "0");
    quand = `, dernier le ${z(d.getDate())}/${z(d.getMonth() + 1)} à ${z(d.getHours())}h${z(d.getMinutes())}`;
  }
  return `Tu en es au point ${r.point} sur ${r.total} - ${faits}${quand}`;
}
