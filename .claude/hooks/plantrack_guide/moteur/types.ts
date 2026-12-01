/* CHECKER, fichier du moteur PlanTrack, remplacé à chaque mise à jour. Ne pas modifier : les réglages du site vivent dans lib/guide/ (hors de moteur/). */
/* ==============================================================================
 * Guide de test intégré — modèle.
 * Porté de Prolearn (`app/lib/guide/types.ts`) pour le lot 2.3 (« voie rapide état du jour »).
 * Adaptation MiamBoost : pas de champ `match` — contrairement à Prolearn, le guide ne se
 * propose JAMAIS tout seul selon l'URL courante (cf. GuideDeTest.tsx) : MiamBoost n'a pas de
 * variable d'environnement fiable pour distinguer « préprod » de « production » (la préprod
 * publique est buildée avec `next build`, donc NODE_ENV=production comme une vraie prod), donc
 * le SEUL garde-fou possible est l'absence totale de montage sans `?guide=` explicite dans
 * l'URL. Un scénario proposé au simple survol d'une page l'aurait rendu visible à un convive.
 * ============================================================================== */

/**
 * Un geste à jouer automatiquement pour Mariella, à l'entrée d'une étape — elle n'a plus à
 * le faire elle-même, seulement à juger le résultat. Ajouté pour le curseur animé
 * (`GuideCurseur.tsx`) : `cible` est un sélecteur CSS résolu via `resolveTarget`
 * (`guide-geometry.ts`), avec repli sur les `cibles` de l'étape si absent.
 */
export type GuideGeste = {
  /** clic : `el.click()`. saisie : pose `valeur` dans un champ (setter natif + events React).
   *  aller : navigue vers `url` — la visite reprend grâce à `sessionStorage` (guide-visite.ts).
   *  Gestes ajoutés le 14/11 (q26, choix Mariella « Apprendre les gestes ») :
   *  touche : appuie sur `touche` (Escape par défaut) dans l'élément visé, ou celui qui a le
   *    focus quand le geste n'a pas de `cible` ; l'événement remonte jusqu'au document.
   *  survol : pose la souris sur l'élément (événements souris + état :hover forcé, pour que
   *    les boutons qui n'apparaissent qu'au survol se montrent vraiment).
   *  glisser : glisse l'élément visé jusqu'à `vers` (glisser-déposer natif ou dnd-kit).
   *  clic-dehors : clique dans le vide (sur `cible` si donnée, sinon sur le fond de page) ;
   *    c'est ce que guettent les menus qui se ferment au clic extérieur.
   *  retour : bouton « Précédent » du navigateur ; comme "aller", toujours le DERNIER.
   *  fichier : dépose le fichier d'essai `fichier` sur un <input type="file"> (la `cible`, ou
   *    celui qu'elle contient) ; sans input, simule un dépôt (dragenter/dragover/drop) sur la zone.
   *  compte : se met à la place de l'autre compte `compte` ("moi" = revenir au sien) via
   *    l'adaptateur `changerCompte` des réglages du site, puis recharge la page ; comme
   *    "aller", toujours le DERNIER (la page se décharge). */
  type: "clic" | "saisie" | "aller" | "touche" | "survol" | "glisser" | "clic-dehors" | "retour" | "fichier" | "compte";
  /** Sélecteur CSS de l'élément à actionner — absent ⇒ repli sur les `cibles` de l'étape
   *  (sauf "touche" et "clic-dehors", qui n'ont pas besoin de cible). */
  cible?: string;
  /** Valeur à saisir (type "saisie" uniquement ; marche aussi sur une liste <select>). */
  valeur?: string;
  /** URL de destination (type "aller" uniquement). */
  url?: string;
  /** Touche à presser (type "touche") : nom `KeyboardEvent.key`, "Escape" par défaut. */
  touche?: string;
  /** Fichier d'essai à déposer (type "fichier" uniquement) : `contenu` (texte) OU `base64`. */
  fichier?: { nom: string; type?: string; contenu?: string; base64?: string };
  /** Compte à endosser (type "compte" uniquement) ; "moi" = revenir à son propre compte. */
  compte?: string;
  /** Sélecteur CSS de l'endroit où déposer (type "glisser" uniquement). */
  vers?: string;
  /** Geste joué SEULEMENT si sa propre `cible` paraît dans les secondes qui suivent ; sinon
   *  il est sauté sans erreur et la suite continue. Jamais de repli sur les `cibles` de
   *  l'étape : un geste conditionnel ne doit pas cliquer autre chose que ce qu'il vise.
   *  Ex. « Continuer » d'un avertissement qui n'apparaît que si le texte a déjà été déposé. */
  siPresent?: boolean;
};

/** Un point à vérifier : où regarder, quoi faire, ce qui doit se passer. */
export type GuideStep = {
  /** Identifiant stable — c'est lui qui porte la progression. */
  id: string;
  /** Titre court affiché en tête de bulle. */
  titre: string;
  /**
   * Sélecteurs de la zone à surligner, du plus précis au plus général : on retient
   * le **premier qui désigne un élément VISIBLE**. Plusieurs candidats parce qu'une
   * page réelle varie (un jeu de données peut ne pas avoir l'élément exact) — mieux
   * vaut se rabattre sur la zone parente que sur rien.
   * Vide ⇒ étape sans ancrage (bulle centrée), pour une consigne générale.
   */
  cibles?: string[];
  /** Ce que Mariella doit faire. */
  action: string;
  /** Ce qu'elle doit voir si c'est bon. */
  attendu: string;
  /** Geste à jouer automatiquement à l'entrée de l'étape (curseur animé) — absent ⇒
   *  comportement actuel inchangé (elle fait le geste elle-même). */
  geste?: GuideGeste;
  /** Gestes SUPPLÉMENTAIRES, joués à la suite de `geste` (d216, 09/11) : par ex. « écrire
   *  la demande » puis « toucher Envoyer ». Chaque geste attend que la page ait réagi au
   *  précédent ; la suite s'arrête au premier échec. Un geste "aller" (navigation) doit
   *  être le DERNIER : la page se décharge, les gestes suivants ne partiraient jamais. */
  gestes?: GuideGeste[];
  /** Identifiant d'étape PlanTrack (ex. "s3") — RETIRÉ DE SERVICE (d138, 31/10) : portait le
   *  verdict vers l'ancien envoi réseau `guide-envoi.ts`, supprimé. Champ laissé TEL QUEL
   *  (type optionnel, jamais lu) pour ne pas forcer une modification des `scenarios.ts` de
   *  chaque site à cette seule occasion — un site peut le retirer de ses propres scénarios
   *  quand il y retouche, rien ne l'y oblige. */
  pt?: string;
  /**
   * Page où se joue ce point (ex. `/aujourdhui`). Hors de cette page, la carte propose
   * « M'emmener au bon endroit » plutôt que de chercher une zone qui ne peut pas y être.
   * Absent ⇒ l'`url` du scénario (porté de Prolearn, commit 958ecde2, demande Mariella 31/10).
   */
  url?: string;
};

/** Une livraison à valider = une suite ordonnée de points. */
export type GuideScenario = {
  /** Identifiant du scénario — choisi dans le panneau (lanceur bas-droite), plus jamais lu
   *  dans une URL (`?guide=` retiré, d138 : « ça ne fonctionne pas par lien, ça fonctionne
   *  par session »). */
  id: string;
  titre: string;
  /** Date de livraison — sert de repère humain dans le registre, ET de condition de
   *  « relivraison » (`guide-etat.ts` : une date différente de celle stockée repart à
   *  zéro — c'est ainsi qu'un point "ko" corrigé redevient à traiter). */
  date: string;
  /** Page concernée, en clair (affiché dans le registre, pas dans la bulle). */
  page: string;
  /** Page de départ (ex. `/aujourdhui`) — là où le bouton « M'emmener au bon endroit »
   *  conduit, pour les points qui n'ont pas leur propre `url` (porté de Prolearn, commit
   *  958ecde2, demande Mariella 31/10). */
  url?: string;
  /** Jamais lu par ce moteur (qui ne propose plus rien tout seul selon l'URL courante : le
   *  lanceur bas-droite remplace toute proposition spontanée). Porté UNIQUEMENT pour qu'un
   *  scénario copié depuis un site qui s'en servait encore reste assignable sans erreur de
   *  type. Depuis le 07/11, il sert aussi au bouton « M'emmener au bon endroit » : sur une
   *  page couverte par `match`, elle n'est pas « hors page » (cf. `GuideDeTest.tsx`). */
  match?: string;
  etapes: GuideStep[];
};

/** Verdict de Mariella sur un point. */
export type StepVerdict = "ok" | "ko" | "bloque";
/* "bloque" (Checker v2, d241) : le point empêche de continuer. Il compte comme NON répondu
 * (le guide reste à traiter) jusqu'à ce que la session le corrige et retire son verdict. */

/** Progression persistée (localStorage) — reprise là où elle s'est arrêtée. */
export type GuideProgress = {
  scenarioId: string;
  /** Index de l'étape courante. */
  index: number;
  /** Verdicts rendus, par id d'étape. */
  verdicts: Record<string, StepVerdict>;
  /** Motif d'un verdict "ko", par id d'étape — optionnel : une progression déjà stockée
   *  avant ce champ reste valable, `chargerProgression` est tolérant à son absence. */
  motifs?: Record<string, string>;
  /** Ids des étapes dont le geste (`GuideStep.geste`) a déjà été joué une fois — sans ça,
   *  revenir sur une étape (←, bilan) le rejouerait à chaque passage. Optionnel pour la
   *  même raison que `motifs`. */
  joues?: string[];
  /** Horodatage ISO (UTC) de pose de chaque verdict LOCAL, par id de point : sert à départager
   *  un verdict local et une marque de correction du serveur (`corriges`). */
  quand?: Record<string, string>;
};

/**
 * Verdict d'une visite CLOSE — transmis à `apresConsigne` (réglages serveur du site) par
 * `consignerGuide` (guide-actions.ts), une fois le compte-rendu écrit dans
 * `.planning/retours-tests.md`. `ko` ne porte que les points en écart (jamais tous les
 * points : un site qui veut tracer, ex. ProLearn/SQLite, n'a besoin que de ça).
 */
export type ResultatGuide = {
  scenarioId: string;
  titre: string;
  statut: "valide" | "a-revoir";
  total: number;
  ko: { id: string; titre: string; note?: string; captures?: string[] }[];
  /** Tous les points jugés, ok compris — pour un site qui trace chaque verdict (ProLearn). */
  points: { id: string; v: StepVerdict; note?: string }[];
  /** d325 : commentaire libre de fin de guide et chemins ABSOLUS des captures de fin. */
  commentaire?: string;
  capturesFin?: string[];
};

/**
 * Réglages CLIENT-safe propres à UN site — `lib/guide/guide-reglages.ts`, comme
 * `scenarios.ts` : jamais dans le moteur, jamais écrasé par la synchro.
 * Défauts (si le site ne fournit pas le champ) : `resoudreUrl` = identité,
 * `ancetresReplies` = aucun.
 */
export type ReglagesGuideClient = {
  /** Remplace l'ancien `resoudreUrl` générique du moteur — transforme l'URL d'un point selon
   *  le pathname courant (ex. ids dynamiques). Absent ⇒ l'URL est utilisée telle quelle. */
  resoudreUrl?: (url: string, pathname: string) => string;
  /** Sélecteurs d'ancêtres repliés à ignorer lors de la recherche d'une cible visible (ex.
   *  ProLearn : `.tn-childwrap.collapsed`) — voir `guide-geometry.ts`. Absent ⇒ aucun. */
  ancetresReplies?: string[];
  /** Adaptateur du geste "compte" : le site se met à la place du compte `compte` ("moi" =
   *  retour à son propre compte), par exemple en appelant sa propre route d'usurpation.
   *  Rend `false` (ou lève) en cas d'échec ; toute autre valeur = succès. Le moteur recharge
   *  ensuite la page. Absent ⇒ le geste "compte" échoue proprement (rien ne casse). */
  changerCompte?: (compte: string) => Promise<boolean | void> | boolean | void;
};

/**
 * Réglages SERVEUR propres à UN site — `lib/guide/guide-reglages-serveur.ts`, jamais dans le
 * moteur, jamais écrasé. `estAdmin` est la SEULE porte qui autorise `guide-actions.ts` à lire
 * ou écrire quoi que ce soit : toute action commence par `await estAdmin()`.
 */
export type ReglagesGuideServeur = {
  /** `true` si la visite en cours est authentifiée comme admin du site — chaque site
   *  implémente avec SA propre session (cookie, JWT…). Jamais de valeur par défaut : un site
   *  qui oublie ce fichier n'a pas de guide du tout, jamais un guide ouvert à tous. */
  estAdmin: () => Promise<boolean>;
  /** Hook optionnel après consignation d'un guide terminé (ex. ProLearn : traçage SQLite). */
  apresConsigne?: (r: ResultatGuide) => Promise<void>;
};
