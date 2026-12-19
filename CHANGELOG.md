# Update logs

## v1.6 — 2026-12-19
**Changé**
- Sprite farm : avant de crafter, TP Areas → Crafting, marche jusqu'à l'enclume, ouvre le menu Crafting et crafte avec le bouton du jeu, puis referme (plus de craft depuis le spawn).

## v1.5 — 2026-12-19
**Ajouté**
- Onglet Sprite farm (Play) : Gem farm (Kings Tomb Mastery) jusqu'à 125 Grey, puis craft au lobby de sprites au hasard (5 Grey une couleur, 30 un Rainbow) jusqu'à 50 par couleur et 25 Rainbow. Passe avant la main farm et le Rift, puis se coupe tout seul. Team et Auto Play preset à part.

**Corrigé**
- Le menu ne plante plus au chargement à cause de la vérification de la rotation (onglets vides).

## v1.4 — 2026-12-18
**Ajouté**
- Onglet Challenges de retour (Play > Challenges) : état de chaque challenge avec sa map, cases Daily, Weekly, Regular (+ choix de Regular #1, #2, #3 quand Regular est coché).
- Tasks > Challenges : « Do challenges as soon as possible ». La Task Farm quitte la farm dès qu'un challenge coché est dispo (sauf en Rift), le joue, puis reprend. Ordre : Daily → Weekly → Regular. Team et preset au choix.

## v1.3 — 2026-12-18
**Ajouté**
- Tasks > Halloween et Rift : option « Active trait ». Pour une unit à 2 traits, choisit lequel est actif pour la tâche. Le menu fait le swap gratuit du jeu au lobby (ex. Ulquiorra Primordial en Halloween, Unbound en Rift).

## v1.2 — 2026-12-17
**Retiré (mis de côté pour l'instant)**
- Onglets Raid, Other mode, Challenges, Units et Summon. Leurs automatisations restent coupées.

**Changé**
- Macro est maintenant dans Task Farm, et sa section Play passe en premier.
- Home : plus de Tip ni de boîte « Control », le bouton Stop everything est direct.
- Tasks : « Refresh teams & presets » descend tout en bas.

**Corrigé**
- Settings > Menu size : le menu ne scintille plus, la taille s'applique quand on relâche la souris.

## v1.1 — 2026-12-15
**Ajouté**
- Commande Discord `/resume` : résumé de la session Task Farm (runs, wins, durée, XP joueur, gems, gold, modes) et tous les drops, triés par rareté. Compte depuis le lancement de la Task Farm.

## v1.0 — 2026-12-15
Première version numérotée. La version s'affiche dans Home et dans le titre du menu.

**Ajouté**
- Bot Discord : `/link`, `/status`, `/farm`, `/task`, `/rift`, `/scrap`, `/lobby` (onglet Discord > Link key).
- Scrap quest (Tasks > Expedition) : Expedition East Town diff 3 jusqu'à 350 Mechanical Scrap, puis retour au main farm.
- Boss Rush : option « Continue » au vote après chaque gate.

**Changé**
- Boss Rush : Continue et choix de carte après 1,5 s (au lieu de 3 s).
- Boss Rush : la macro suit les vraies entrées de gate et le retour au boss.
- Webhook Boss Rush : un seul par run complète, plus un par gate.
- Stop everything : 2 clics en moins de 3 s.

**Corrigé**
- Rift sauté pour l'heure : le menu attend 20 s au lobby que les portails apparaissent.
- Crash du menu au chargement (onglets vides) quand la Scrap quest était cochée.
