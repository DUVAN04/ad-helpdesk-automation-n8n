[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9._-]{1,64}$')]
    [string]$Usuario,

    [Parameter(Mandatory)]
    [string]$NombreRemitente,

    [Parameter(Mandatory)][ValidateSet('ResetClave', 'Desbloquear')]
    [string]$Accion
)

# ---------------------------- Configuración ----------------------------
$LongitudClave      = 14   # mínimo 4
$CooldownDias       = 0    # 0 = sin cooldown (útil para pruebas)
$ForzarCambioLogin  = $false
$MinCoincidencias   = 2    # palabras del nombre en AD que deben aparecer en el remitente
# -----------------------------------------------------------------------

[Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

function Write-Resultado {
    param([bool]$Success, [string]$Estado, [string]$Mensaje, [string]$ClaveTemporal)
    $r = [ordered]@{
        success = $Success
        estado  = $Estado
        accion  = $Accion
        usuario = $Usuario
        mensaje = $Mensaje
    }
    if ($ClaveTemporal) { $r.clave_temporal = $ClaveTemporal }
    $r.timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

    [Console]::Out.WriteLine(($r | ConvertTo-Json -Compress))
    [Console]::Out.Flush()
    # Cierre explícito para no dejar colgada la sesión SSH de n8n
    [Environment]::Exit([int](-not $Success))
}

function New-ClaveSegura {
    param([int]$Longitud = 14)

    $grupos = @(
        'ABCDEFGHJKLMNPQRSTUVWXYZ',   # mayúsculas (sin I, O)
        'abcdefghijkmnopqrstuvwxyz',  # minúsculas (sin l)
        '23456789',                   # números (sin 0, 1)
        '!@#%&*+?'                    # especiales
    )
    $todos = -join $grupos
    $rng   = [Security.Cryptography.RandomNumberGenerator]::Create()

    # Índice aleatorio uniforme [0, max) con rechazo para evitar sesgo de módulo
    $indice = {
        param([int]$max)
        $buf    = New-Object byte[] 4
        $limite = [uint64]4294967296 - ([uint64]4294967296 % [uint64]$max)
        do {
            $rng.GetBytes($buf)
            $n = [uint64][BitConverter]::ToUInt32($buf, 0)
        } while ($n -ge $limite)
        [int]($n % [uint64]$max)
    }

    try {
        # 1 carácter garantizado de cada grupo + relleno del conjunto completo
        $chars = [System.Collections.Generic.List[char]]::new()
        foreach ($g in $grupos) { $chars.Add($g[(& $indice $g.Length)]) }
        while ($chars.Count -lt $Longitud) { $chars.Add($todos[(& $indice $todos.Length)]) }

        # Fisher-Yates para que los garantizados no queden siempre al inicio
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = & $indice ($i + 1)
            $chars[$i], $chars[$j] = $chars[$j], $chars[$i]
        }
        -join $chars
    }
    finally { $rng.Dispose() }
}

function ConvertTo-PalabrasLimpias {
    param([string]$Texto)
    $sinTildes = ($Texto.ToLowerInvariant().Normalize([Text.NormalizationForm]::FormD)) -replace '\p{Mn}', ''
    $limpio    = ($sinTildes -replace '[._-]', ' ') -replace '[^a-z\s]', ''
    $limpio -split '\s+' | Where-Object { $_ }
}

# --- Módulo AD ---
try { Import-Module ActiveDirectory -ErrorAction Stop }
catch { Write-Resultado $false 'ERROR' 'No se pudo cargar el módulo ActiveDirectory.' }

# --- 1) Obtener usuario ---
try {
    $cuenta = Get-ADUser -Identity $Usuario -Properties Enabled, PasswordLastSet, LockedOut
}
catch [Microsoft.ActiveDirectory.Management.ADIdentityNotFoundException] {
    Write-Resultado $false 'NO_EXISTE' "El usuario '$Usuario' no existe en Active Directory."
}
catch {
    Write-Resultado $false 'ERROR' "Error consultando AD: $($_.Exception.Message)"
}

if (-not $cuenta.Enabled) {
    Write-Resultado $false 'DENEGADO' 'La cuenta está deshabilitada. Consulte con HelpDesk.'
}

# --- 2) Validación de identidad (nombre del remitente vs. nombre en AD) ---
$palabrasRemitente = ConvertTo-PalabrasLimpias $NombreRemitente
$palabrasAD        = ConvertTo-PalabrasLimpias $cuenta.Name
$coincidencias     = @($palabrasAD | Where-Object { $palabrasRemitente -contains $_ }).Count

if ($coincidencias -lt $MinCoincidencias) {
    Write-Resultado $false 'FRAUDE_DETECTADO' 'El nombre del correo no coincide con el registro en AD. Petición denegada.'
}

# --- 3) Acciones ---
try {
    switch ($Accion) {

        'Desbloquear' {
            if (-not $cuenta.LockedOut) {
                Write-Resultado $true 'INFO' 'La cuenta no se encontraba bloqueada.'
            }
            Unlock-ADAccount -Identity $Usuario
            Write-Resultado $true 'OK' 'Cuenta desbloqueada. Puede iniciar sesión con su clave actual.'
        }

        'ResetClave' {
            if ($CooldownDias -gt 0 -and $cuenta.PasswordLastSet) {
                $dias = ((Get-Date) - $cuenta.PasswordLastSet).TotalDays
                if ($dias -lt $CooldownDias) {
                    Write-Resultado $false 'COOLDOWN' ('La contraseña ya fue cambiada hace {0:N1} días.' -f $dias)
                }
            }

            $clave = New-ClaveSegura -Longitud $LongitudClave
            Set-ADAccountPassword -Identity $Usuario -Reset `
                -NewPassword (ConvertTo-SecureString $clave -AsPlainText -Force)
            Unlock-ADAccount -Identity $Usuario
            if ($ForzarCambioLogin) { Set-ADUser -Identity $Usuario -ChangePasswordAtLogon $true }

            Write-Resultado $true 'OK' 'Cuenta restablecida y desbloqueada correctamente.' -ClaveTemporal $clave
        }
    }
}
catch {
    Write-Resultado $false 'ERROR' "No se pudo completar la acción: $($_.Exception.Message)"
}