# Active Directory HelpDesk Automation

![Arquitectura](screenshots/01-architecture.png)

Las cuentas de VPN bloqueadas y las contraseñas olvidadas consumían tiempo del Soporte Nivel 1 y se resolvían enviando claves temporales en texto plano por correo o chat. Este proyecto automatiza el ciclo completo: el usuario escribe un correo en lenguaje natural, una IA entiende qué necesita, el sistema valida su identidad en varias capas, ejecuta la acción en Active Directory y responde en aproximadamente un minuto. **La contraseña nunca viaja por correo**: llega como un enlace que caduca.

**Qué demuestra:** administración de Active Directory · scripting avanzado en PowerShell · automatización con n8n · integración de IA con salida estructurada · seguridad por capas · Docker y Linux · virtualización con Proxmox.

---

## Cómo funciona

```mermaid
%%{init: {'flowchart': {'nodeSpacing': 25, 'rankSpacing': 35}}}%%
flowchart LR
    A[Gmail Trigger] --> B[IA Groq<br/>gpt-oss-120b]
    B --> C[Validación<br/>JavaScript]
    C --> D{¿Pasa?}
    D -- No --> E[Correo de<br/>rechazo]
    D -- Sí --> F[SSH → PowerShell<br/>Active Directory]
    F --> G{¿Reset?}
    G -- Sí --> H[Password Pusher<br/>+ correo con enlace]
    G -- No --> J[Correo de<br/>desbloqueo]
```

---

## Demo

<details open>
<summary><b>Restablecimiento de contraseña</b></summary>

<br>

**1. Correo entrante**

![Correo entrante](screenshots/02-reset-password-01-incoming-email.png)

**2. Ejecución en n8n**

![Ejecución en n8n](screenshots/03-reset-password-02-n8n-workflow-success.png)

**3. Correo con el enlace seguro**

![Correo con enlace](screenshots/04-reset-password-03-email-sent.png)

**4. Enlace y clave temporal en Password Pusher**

<img src="screenshots/05-reset-password-04-pwpush-link.png" width="49%" alt="Enlace de Password Pusher"> <img src="screenshots/06-reset-password-05-pwpush-secret.png" width="49%" alt="Clave temporal">

</details>

<details>
<summary><b>Desbloqueo de cuenta</b></summary>

<br>

**1. Correo entrante**

![Correo entrante](screenshots/07-unlock-account-01-incoming-email.png)

**2. Ejecución en n8n**

![Ejecución en n8n](screenshots/08-unlock-account-02-n8n-workflow-success.png)

**3. Confirmación recibida**

![Confirmación](screenshots/09-unlock-account-03-email-sent.png)

</details>

<details>
<summary><b>Rechazo por validación de seguridad</b></summary>

<br>

**1. Correo con un usuario que no coincide con el remitente**

![Correo entrante](screenshots/10-security-validation-01-incoming-email.png)

**2. Flujo detenido en la rama de rechazo**

![Flujo detenido](screenshots/11-security-validation-02-n8n-workflow-rejected.png)

**3. Notificación automática al usuario**

![Notificación de rechazo](screenshots/12-security-validation-03-email-rejected.png)

</details>

---

## Seguridad en tres capas

La IA **solo clasifica**: no tiene permisos ni herramientas para actuar. Todo lo que dice se valida en código antes de tocar el directorio.

| Capa | Dónde | Qué valida |
| :--- | :--- | :--- |
| **1** | n8n (JavaScript) | Acción permitida, dominio autorizado, formato `nombre.apellido` y que cada parte del usuario aparezca en el nombre del remitente. |
| **2** | Script PowerShell | Formato y acción otra vez, existencia en AD, cuenta habilitada, coincidencia del nombre con el registro real de AD y *cooldown* entre cambios. |
| **3** | Entrega | Enlace cifrado con Password Pusher: caduca a las 24 horas o a las 2 visualizaciones. |

---

## Componentes clave

### Script PowerShell

[`scripts/reset-unlock-AD.ps1`](scripts/reset-unlock-AD.ps1) es el único componente que modifica Active Directory. Revalida todo por su cuenta y responde siempre con un JSON (`success`, `estado`, `mensaje` y, en un restablecimiento, `clave_temporal`). Su comportamiento se ajusta en el bloque inicial:

```powershell
$LongitudClave      = 14   # mínimo 4
$CooldownDias       = 0    # 0 = sin cooldown (útil para pruebas)
$ForzarCambioLogin  = $false
$MinCoincidencias   = 2    # palabras del nombre en AD que deben aparecer en el remitente
```

| Variable | Qué controla |
| :--- | :--- |
| `$LongitudClave` | Longitud de la contraseña temporal. |
| `$CooldownDias` | Días mínimos entre restablecimientos de una misma cuenta (`PasswordLastSet`). |
| `$ForzarCambioLogin` | Obliga al usuario a cambiar la clave en su próximo inicio de sesión. |
| `$MinCoincidencias` | Palabras del nombre en AD que deben aparecer en el nombre del remitente. |

Antes de actuar comprueba que el usuario exista, que la cuenta esté habilitada y que el nombre del remitente coincida con el registro de AD. La clave temporal se genera con un generador criptográfico, incluye mayúsculas, minúsculas, números y especiales, y excluye caracteres ambiguos como `l`, `O` o `0`.

### IA: Groq + `openai/gpt-oss-120b`

El modelo corre en el **plan gratuito** de Groq (30 solicitudes y 8 000 tokens por minuto; 1 000 solicitudes y 200 000 tokens por día, según Groq), con una API compatible con OpenAI que se conecta al nodo estándar de n8n. No hay palabras clave programadas: **el prompt define la intención**. Le indica al modelo su rol, que responda únicamente con `{"accion": "...", "usuario": "..."}`, cuándo clasificar `ResetClave`, `Desbloquear` o `null`, y que un usuario que falló y quedó bloqueado es siempre `Desbloquear`. Como el correo lo escribe un tercero, la respuesta del modelo nunca se ejecuta directamente: pasa por las validaciones de la capa 1.

Prompt completo: [`prompt/helpdesk-classifier-prompt.txt`](prompt/helpdesk-classifier-prompt.txt)

### Password Pusher

[Password Pusher](https://pwpush.com) crea enlaces cifrados que se autodestruyen, lo que evita dejar contraseñas en texto plano en el correo. El flujo usa su API pública, sin cuenta, y el usuario recibe solo el enlace:

```http
POST https://pwpush.com/p.json
{ "password": { "payload": "<clave>", "expire_after_days": 1, "expire_after_views": 2 } }
```

---

## Laboratorio

Desplegado sobre **Proxmox VE 9.3.1**, con el servidor de automatización separado del controlador de dominio.

![Laboratorio Proxmox](screenshots/00-promox-lab-environment.png)

| VM | Hostname | Sistema | Rol |
| :-: | :--- | :--- | :--- |
| `102` | `lab-win-server-2022` | Windows Server 2022 | Active Directory + OpenSSH Server + script |
| `103` | `lab-rocky-01` | Rocky Linux | Docker + n8n |

El flujo y el script se diseñaron y probaron primero en **Windows Server 2012** y se migraron y validaron en **2022**. Funcionan en ambos si están el módulo `ActiveDirectory` y OpenSSH Server.

---

## Instalación

<details>
<summary><b>1. n8n en Docker (Rocky Linux)</b></summary>

<br>

```bash
sudo dnf install -y dnf-plugins-core
sudo dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
sudo dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
sudo systemctl enable --now docker
```

`docker-compose.yml`:

```yaml
services:
  n8n:
    image: docker.n8n.io/n8nio/n8n
    container_name: n8n
    restart: unless-stopped
    ports:
      - "5678:5678"
    environment:
      - GENERIC_TIMEZONE=America/Bogota
      - TZ=America/Bogota
      - N8N_SECURE_COOKIE=false   # solo laboratorio; en producción usa HTTPS
    volumes:
      - n8n_data:/home/node/.n8n

volumes:
  n8n_data:
```

```bash
docker compose up -d
sudo firewall-cmd --permanent --add-port=5678/tcp && sudo firewall-cmd --reload
```

Después, en n8n: **Workflows → Import from File** y selecciona `workflow/directory-active-automation.json`. El archivo no incluye credenciales; las asignas en los pasos siguientes.

</details>

<details>
<summary><b>2. Gmail (OAuth2 en Google Cloud)</b></summary>

<br>

1. Crea un proyecto en [Google Cloud Console](https://console.cloud.google.com/) y habilita **Gmail API**.
2. Configura la pantalla de consentimiento como **Externa** y agrega tu cuenta como usuario de prueba.
3. Crea un **ID de cliente OAuth** de tipo *Aplicación web*.
4. En n8n crea una credencial **Gmail OAuth2 API**, copia la *OAuth Redirect URL* que muestra y regístrala en Google Cloud. Pega el Client ID y el Client Secret.
5. Asigna la credencial a los **cuatro nodos de Gmail**.
6. En `Gmail Trigger`, cambia el filtro *Sender* por el remitente autorizado.

Si la app queda en estado *Testing*, el token caduca a los 7 días. Google exige HTTPS en las URL de redirección que no sean `localhost`.

</details>

<details>
<summary><b>3. Groq (IA)</b></summary>

<br>

1. Genera una API key en [console.groq.com](https://console.groq.com/).
2. En n8n crea una credencial **OpenAI API** con esa clave y **Base URL** `https://api.groq.com/openai/v1`.
3. En `OpenAI Chat Model`, elige el modelo `openai/gpt-oss-120b` (si no aparece en la lista, usa el modo **ID** y escríbelo).

</details>

<details>
<summary><b>4. Windows Server: OpenSSH y script</b></summary>

<br>

```powershell
Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
Set-Service -Name sshd -StartupType Automatic
Start-Service sshd
New-NetFirewallRule -Name sshd -DisplayName "OpenSSH Server (sshd)" `
  -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22
Get-Module -ListAvailable ActiveDirectory   # debe existir el módulo
```

En Windows Server 2012 instala [Win32-OpenSSH](https://github.com/PowerShell/Win32-OpenSSH/releases) manualmente.

1. Copia `scripts/reset-unlock-AD.ps1` a `C:\Scripts\` y guárdalo como **UTF-8 con BOM** (si no, los acentos salen corruptos en Windows PowerShell 5.1).
2. En n8n crea la credencial **SSH (Password)** del nodo `Execute a command`.
3. En `Code in JavaScript`, cambia `DOMINIOS_PERMITIDOS` por tu dominio corporativo (`@gmail.com` está solo para la demo).

El nodo ejecuta:

```text
powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File C:\Scripts\reset-unlock-AD.ps1 -Usuario <usuario> -NombreRemitente "<nombre>" -Accion <accion>
```

</details>
