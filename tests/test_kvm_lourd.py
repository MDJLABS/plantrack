"""Tests de la file d'attente kvm-lourd (fonctions pures uniquement)."""
import importlib.machinery
import importlib.util
import sys
import tempfile
import types
import unittest
from pathlib import Path

CHEMIN = Path(__file__).resolve().parent.parent / "deploiement" / "charge" / "kvm-lourd"
_loader = importlib.machinery.SourceFileLoader("kvm_lourd", str(CHEMIN))
_spec = importlib.util.spec_from_loader("kvm_lourd", _loader)
kl = importlib.util.module_from_spec(_spec)
sys.modules["kvm_lourd"] = kl
_loader.exec_module(kl)

GO = 1024 ** 3
MO = 1024 ** 2


def hist(type_, projet, pics=(), durees=()):
    h = [{"type": type_, "projet": projet, "pic": p} for p in pics]
    h += [{"type": type_, "projet": projet, "duree": d} for d in durees]
    return h


def entree(id_, qui, estimation, inscrit, etat="attente"):
    # pid fictif : gelee() rend False sur OSError
    return kl.Entree(id=id_, pid=999999999, debut_pid=0, qui=qui, type="gradle",
                     projet="p", estimation=estimation, inscrit_le=inscrit, etat=etat)


def meminfo(total_kb, dispo_kb, swap_kb=None):
    f = tempfile.NamedTemporaryFile("w", suffix=".meminfo", delete=False)
    f.write(f"MemTotal: {total_kb} kB\nMemAvailable: {dispo_kb} kB\n")
    if swap_kb is not None:
        f.write(f"SwapFree: {swap_kb} kB\n")
    f.close()
    return Path(f.name)


class TestEstimer(unittest.TestCase):
    T = kl.TypeLourd("tests", 1536 * MO, None, None)

    def test_moins_de_3_pics_inchange(self):
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", [100 * MO, 200 * MO])), self.T.depart)

    def test_3_pics_sous_le_depart(self):
        pics = [190 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), max(int(1.2 * 190 * MO), kl.PLANCHER_APPRIS))
        self.assertLess(kl.estimer(self.T, "p", hist("tests", "p", pics)), self.T.depart)

    def test_plancher_appris(self):
        pics = [10 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), 256 * MO)

    def test_au_dessus_du_plancher(self):
        pics = [690 * MO] * 3
        self.assertEqual(kl.estimer(self.T, "p", hist("tests", "p", pics)), int(1.2 * 690 * MO))


class TestCourte(unittest.TestCase):
    def test_deux_mesures_false(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[10, 20]), 120))

    def test_trois_mesures_mediane_courte(self):
        self.assertTrue(kl.courte("tests", "p", hist("tests", "p", durees=[10, 50, 400]), 120))

    def test_mediane_longue(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[100, 300, 400]), 120))

    def test_seuil_nul(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "p", durees=[1, 1, 1]), 0))

    def test_autre_projet_ignore(self):
        self.assertFalse(kl.courte("tests", "p", hist("tests", "q", durees=[1, 1, 1]), 120))


class TestPeutPartirCourte(unittest.TestCase):
    def cas(self, dispo):
        devant = entree("a", "humain", int(3.9 * GO), 1)
        moi = entree("b", "agent", int(0.5 * GO), 2)
        return moi, [devant, moi], dispo

    def test_sans_courte_bloquee(self):
        moi, es, d = self.cas(int(2.9 * GO))
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0))

    def test_avec_courte_passe_devant(self):
        moi, es, d = self.cas(int(2.9 * GO))
        self.assertTrue(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_devant_rentre_bloque_meme_avec_courte(self):
        moi, es, d = self.cas(5 * GO)
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_moi_trop_grosse(self):
        moi, es, d = self.cas(int(0.3 * GO))
        self.assertFalse(kl.peut_partir(moi, es, d, 6 * GO, 0, courte=True))

    def test_devant_geante_ne_bloque_plus(self):
        devant = entree("a", "humain", 8 * GO, 1)
        moi = entree("b", "agent", int(0.5 * GO), 2)
        self.assertFalse(kl.peut_partir(moi, [devant, moi], 3 * GO, 6 * GO, 0))
        self.assertTrue(kl.peut_partir(moi, [devant, moi], 3 * GO, 6 * GO, 0, courte=True))


class TestFamineMemoire(unittest.TestCase):
    def cfg(self, swap_kb=2.5 * 1024 * 1024):
        mi = meminfo(16 * 1024 * 1024, int(4.2 * 1024 * 1024), int(swap_kb) if swap_kb is not None else None)
        return types.SimpleNamespace(meminfo=mi, libre=5.0)

    def test_swap_libre(self):
        self.assertEqual(kl.swap_libre(self.cfg().meminfo), int(2.5 * 1024 * 1024) * 1024)

    def test_swap_libre_absent(self):
        self.assertEqual(kl.swap_libre(self.cfg(swap_kb=None).meminfo), 0)

    def test_dispo_famine(self):
        attendu = 4.2 * GO - 0.8 * GO + 1.25 * GO
        self.assertAlmostEqual(kl.dispo_famine(self.cfg()), attendu, delta=4096)

    def test_tete_admise_avec_la_marge_famine(self):
        tete = entree("a", "agent", int(3.9 * GO), 1)
        es = [tete]
        self.assertFalse(kl.peut_partir(tete, es, int(2.7 * GO), 6 * GO, 0))
        self.assertTrue(kl.decision_famine(True, True, tete, es, kl.dispo_famine(self.cfg()), 6 * GO))

    def test_refusee_avec_2_7_go(self):
        tete = entree("a", "agent", int(3.9 * GO), 1)
        self.assertFalse(kl.decision_famine(True, True, tete, [tete], int(2.7 * GO), 6 * GO))

    def test_pas_de_famine_pas_de_decision(self):
        tete = entree("a", "agent", int(3.9 * GO), 1)
        self.assertFalse(kl.decision_famine(False, True, tete, [tete], 5 * GO, 6 * GO))
        self.assertFalse(kl.decision_famine(True, False, tete, [tete], 5 * GO, 6 * GO))

    def test_priorite_respectee(self):
        devant = entree("a", "humain", int(3.9 * GO), 1)
        moi = entree("b", "agent", int(3.9 * GO), 2)
        self.assertFalse(kl.decision_famine(True, True, moi, [devant, moi], int(4.65 * GO), 6 * GO))



class TestFileFigee(unittest.TestCase):
    def test_conditions_reunies(self):
        self.assertTrue(kl.file_figee(True, 1, 700, 600, False))

    def test_rien_ne_tourne_faux(self):
        self.assertFalse(kl.file_figee(False, 1, 700, 600, False))

    def test_pas_la_premiere(self):
        self.assertFalse(kl.file_figee(True, 2, 700, 600, False))

    def test_pas_assez_attendu(self):
        self.assertFalse(kl.file_figee(True, 1, 599, 600, False))

    def test_famine_desactivee(self):
        self.assertFalse(kl.file_figee(True, 1, 9999, 0, False))

    def test_deja_signalee(self):
        self.assertFalse(kl.file_figee(True, 1, 700, 600, True))

    def test_rang(self):
        a, b, c = entree("a", "agent", 1, 1), entree("b", "humain", 1, 5), entree("c", "agent", 1, 2)
        self.assertEqual(kl.rang_attente(b, [a, b, c]), 1)
        self.assertEqual(kl.rang_attente(a, [a, b, c]), 2)

    def test_rang_ignore_les_en_cours(self):
        a, b = entree("a", "agent", 1, 1, "en_cours"), entree("b", "agent", 1, 2)
        self.assertEqual(kl.rang_attente(b, [a, b]), 1)


if __name__ == "__main__":
    unittest.main()
