# Travaux longs de ClipFlow

ClipFlow cible iOS 26. Lorsqu’une opération démarre au premier plan, l’application demande du temps pour la continuer avec BGContinuedProcessingTask. Elle utilise aussi une assertion UIKit de courte durée et demande une occasion de reprise avec BGProcessingTask. iOS décide du temps accordé. L’app relit également ses travaux à son ouverture et au retour au premier plan.

| Chemin | Ce qui est conservé | Reprise |
|---|---|---|
| Rushs de Photos, y compris iCloud | Identifiant Photos lorsqu’il est disponible, ordre de sélection, ordre dans la timeline, progression et copie source achevée | PhotoKit ou fournisseur du sélecteur au premier import. Un transfert partiel peut recommencer. Une copie complète passe directement à l’extraction des métadonnées. Un accès Photos insuffisant peut nécessiter une nouvelle sélection. |
| Images d’incrustation | Projet, identifiant Photos, rapport vidéo et fichier reçu | Relecture de la source reçue ou nouvelle demande à Photos. L’insertion du calque et la clôture du travail partagent une sauvegarde SwiftData. La feuille d’incrustations permet de reprendre ou d’annuler. |
| Musique depuis Fichiers ou iCloud Drive | Référence au fichier, nom de destination, projet en attente et analyse rythmique terminée | Lecture coordonnée auprès du fournisseur. Une copie complète sert à l’analyse suivante. Le fournisseur doit encore autoriser l’accès. |
| Préparation d’un passage et analyse du mouvement | Plage choisie, intention de la mettre en cache, intervalle d’analyse et fichiers terminés | Recalcul d’une étape incomplète à partir du rush local. Les fichiers de remplacement sont publiés après vérification. |
| Export de clips et recadrage | Ordre de la file, pause utilisateur, progression, rendu prêt et reçu Photos | Reprise du prochain passage. Un encodage interrompu peut repartir du début. Un rendu prêt est réutilisé. |
| Export du montage et lissage | Plan résolu, temps rationnels, sources, recadrage, incrustations, musique, lissages terminés, rendu prêt et reçu Photos | Reconstruction à partir du plan sauvegardé. Avant un nouvel enregistrement, ClipFlow vérifie le reçu. S’il est impossible à vérifier, l’export signale cette incertitude. |
| Vignettes, préécoute, aperçu du montage | Sources du projet et caches disponibles | Présentations temporaires liées à l’écran. Elles se reconstruisent à la demande. |

Le verrouillage et le passage dans une autre application peuvent laisser le travail continuer. Après suspension ou arrêt du processus par iOS, la file attend un nouveau créneau système ou l’ouverture de ClipFlow. Après une fermeture forcée depuis le sélecteur d’apps, il faut rouvrir ClipFlow. Une écriture que Photos a déjà acceptée peut aboutir même si l’utilisateur touche ensuite « Annuler ».

La progression enregistrée indique le dernier point observé. PhotoKit et les encodeurs peuvent recommencer un fichier ou une passe. Les données d’import et de montage restent dans le conteneur de l’application. Les statistiques développeur utilisent un stockage distinct, sans référence aux projets ni aux médias.
