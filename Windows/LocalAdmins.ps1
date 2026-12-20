<#
  Liste des comptes administrateurs locaux d'un poste
  NinjaOne : PowerShell - Windows - Executer en tant que : Systeme - delai conseille : 2 min

  Contexte d'execution :
  - SYSTEME (recommande) : tout fonctionne, y compris le champ personnalise NinjaOne.
  - UTILISATEUR CONNECTE : la liste reste complete (lire le groupe Administrateurs ne demande
    aucun droit particulier), mais il n'y a aucune raison de le lancer ainsi.
  Le contexte reel est affiche en tete de sortie, pour lever le doute a la lecture du resultat.

  LECTURE SEULE : le script ne modifie rien sur le poste.

  Ce qu'il fait :
  - retrouve le groupe Administrateurs par son SID (S-1-5-32-544), donc quelle que soit la
    langue de Windows ("Administrators", "Administrateurs", "Administratoren"...) ;
  - liste chaque membre avec son type : compte local, compte de domaine, compte Entra ID
    (Azure AD), groupe, compte Administrateur integre (RID 500), ou SID orphelin (compte
    supprime dont il ne reste que l'identifiant) ;
  - pour les comptes locaux : actif ou desactive, date de derniere connexion ;
  - optionnel : compare a une liste de comptes attendus et signale les autres.

  Pourquoi ADSI plutot que Get-LocalGroupMember : Get-LocalGroupMember echoue sur tout le
  groupe des qu'il contient un SID orphelin ou certains comptes Entra ID (erreur 1789).
  C'est justement sur ces postes-la qu'on a besoin de la liste.

  Code de sortie :
    0 = liste obtenue (et, si $Attendus est renseigne, aucun membre inattendu)
    1 = au moins un membre ne figure pas dans $Attendus
    2 = erreur (groupe introuvable, ADSI indisponible...)
#>

# --- Parametres -----------------------------------------------------------------------------
# Comptes consideres comme normaux. Vide = pas de comparaison, simple inventaire.
# Accepte un nom court ("Administrateur"), DOMAINE\nom, ou un SID.
# Exemple : $Attendus = @('Administrateur', 'MONDOMAINE\Admins du domaine', 'MONDOMAINE\GG-Admins-Postes')
$Attendus = @()

# Champ personnalise NinjaOne (texte) a remplir avec le resume. Vide = desactive.
$ChampNinja = ''
# --------------------------------------------------------------------------------------------

$ErrorActionPreference = 'Stop'

function Convert-SidBytes([byte[]]$Bytes) {
    try { return (New-Object System.Security.Principal.SecurityIdentifier($Bytes, 0)).Value } catch { return $null }
}

function Get-MemberType([string]$Sid, [string]$Domaine, [string]$Classe, [string]$Ordi, [string]$SidMachine) {
    if (-not $Sid)                                   { return 'Inconnu' }
    if ($Sid -like 'S-1-12-1-*')                     { return 'Entra ID' }
    if ($SidMachine -and $Sid -like "$SidMachine-500") { return 'Administrateur integre' }
    if ($Classe -eq 'Group' -and $Sid -like 'S-1-5-32-*') { return 'Groupe integre' }
    if ($SidMachine -and $Sid -like "$SidMachine-*") { if ($Classe -eq 'Group') { return 'Groupe local' } else { return 'Compte local' } }
    if ($Classe -eq 'Group')                         { return 'Groupe de domaine' }
    return 'Compte de domaine'
}

try {
    $ordi = $env:COMPUTERNAME

    # Contexte reel d'execution (SYSTEME ou utilisateur, eleve ou non)
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $eleve = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $contexte = if ($id.User.Value -eq 'S-1-5-18') { 'SYSTEME' } elseif ($eleve) { "utilisateur $($id.Name) (eleve)" } else { "utilisateur $($id.Name) (non eleve)" }

    # Nom localise du groupe Administrateurs, retrouve par son SID bien connu.
    $sidAdmins = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $nomGroupe = ($sidAdmins.Translate([System.Security.Principal.NTAccount]).Value -split '\\')[-1]

    # SID de la machine (prefixe commun a tous les comptes locaux), via un compte local quelconque.
    $sidMachine = $null
    try {
        $unLocal = Get-CimInstance -ClassName Win32_UserAccount -Filter "LocalAccount=True" | Select-Object -First 1
        if ($unLocal) { $sidMachine = ($unLocal.SID -replace '-\d+$', '') }
    } catch { }

    # Comptes locaux : etat et derniere connexion (Get-LocalUser existe a partir de Windows 10 / PS 5.1).
    $locaux = @{}
    if (Get-Command Get-LocalUser -ErrorAction SilentlyContinue) {
        foreach ($u in Get-LocalUser) { $locaux[$u.SID.Value] = $u }
    }

    $groupe = [ADSI]"WinNT://./$nomGroupe,group"
    $membres = @($groupe.psbase.Invoke('Members'))

    $resultats = foreach ($m in $membres) {
        $classe = $m.GetType().InvokeMember('Class',   'GetProperty', $null, $m, $null)
        $chemin = $m.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $m, $null)
        $sid = $null
        try { $sid = Convert-SidBytes ($m.GetType().InvokeMember('objectSid', 'GetProperty', $null, $m, $null)) } catch { }

        # ADsPath : WinNT://DOMAINE/nom, WinNT://DOMAINE/ORDI/nom, ou WinNT://S-1-5-... (orphelin)
        $parties = ($chemin -replace '^WinNT://', '') -split '/'
        $orphelin = ($parties.Count -eq 1 -and $parties[0] -like 'S-1-*')
        if ($orphelin) { $sid = $parties[0]; $nom = $sid; $domaine = '' }
        else { $nom = $parties[-1]; $domaine = $parties[0] }

        $type = if ($orphelin) { 'SID orphelin' } else { Get-MemberType $sid $domaine $classe $ordi $sidMachine }
        $affiche = if ($orphelin) { $sid } elseif ($domaine -and $domaine -ne $ordi -and $type -notlike '*integre*' -and $type -notlike '*local*') { "$domaine\$nom" } else { $nom }

        $etat = ''; $derniere = ''
        if ($sid -and $locaux.ContainsKey($sid)) {
            $u = $locaux[$sid]
            $etat = if ($u.Enabled) { 'actif' } else { 'desactive' }
            $derniere = if ($u.LastLogon) { $u.LastLogon.ToString('yyyy-MM-dd HH:mm') } else { 'jamais' }
        }

        $attendu = $null
        if ($Attendus.Count -gt 0) {
            $attendu = [bool]($Attendus | Where-Object { $_ -ieq $affiche -or $_ -ieq $nom -or $_ -ieq $sid })
        }

        [PSCustomObject]@{
            Membre   = $affiche
            Type     = $type
            Etat     = $etat
            Derniere = $derniere
            SID      = $sid
            Attendu  = $attendu
        }
    }
    $resultats = @($resultats | Sort-Object Type, Membre)

    Write-Output "Administrateurs locaux de $ordi (groupe '$nomGroupe') : $($resultats.Count) membre(s)"
    Write-Output "Contexte d'execution : $contexte"
    Write-Output ''
    $resultats | Format-Table Membre, Type, Etat, @{n='Derniere connexion';e={$_.Derniere}}, SID -AutoSize | Out-String -Width 200 | Write-Output

    $orphelins  = @($resultats | Where-Object Type -eq 'SID orphelin')
    $inattendus = @($resultats | Where-Object { $_.Attendu -eq $false })
    $integreActif = @($resultats | Where-Object { $_.Type -eq 'Administrateur integre' -and $_.Etat -eq 'actif' })

    if ($orphelins.Count)    { Write-Output "A verifier : $($orphelins.Count) SID orphelin(s) (compte supprime, droit d'administration reste en place)." }
    if ($integreActif.Count) { Write-Output "A verifier : le compte Administrateur integre (RID 500) est actif." }
    if ($inattendus.Count)   { Write-Output "NON ATTENDU : $(($inattendus.Membre) -join ', ')" }

    if ($ChampNinja -and (Get-Command Ninja-Property-Set -ErrorAction SilentlyContinue)) {
        $resume = ($resultats | ForEach-Object { "$($_.Membre) [$($_.Type)]" }) -join '; '
        Ninja-Property-Set $ChampNinja $resume
    }

    if ($inattendus.Count) { exit 1 } else { exit 0 }
}
catch {
    Write-Output "ERREUR : $($_.Exception.Message)"
    exit 2
}
