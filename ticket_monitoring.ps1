# ticket_monitoring.ps1 - GiGi Outlook Monitor
# Polls every 30 seconds, only processes INC tickets from ServiceNow

$GIGI_URL      = "http://127.0.0.1:5000/ticket"
$STATUS_URL    = "http://127.0.0.1:5000/status"
$POLL_INTERVAL = 30
$EDGE_PATH     = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
$TEST_MODE     = $false

# -- DUPLICATE GUARD ---------------------------------------
$processedTickets = @{}

# -- PARSER -----------------------------------------------
function Parse-TicketDetails($body, $htmlBody) {
    $fields = @{}

    # -- SINGLE LINE FIELDS --------------------------------
    $patterns = @{
        "ticket_id"   = "Incident ticket number[:\s]+([A-Z]+\d+)"
        "user_name"   = "User name[:\s]+(.+)"
        "priority"    = "Priority[:\s]+(.+)"
        "Description" = "Description[:\s]+(.+)"
    }

    foreach ($key in $patterns.Keys) {
        $match = [regex]::Match($body, $patterns[$key], [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        $fields[$key] = if ($match.Success) { $match.Groups[1].Value.Trim() } else { "" }
    }

    # -- MULTILINE DESCRIPTION ----------------------------
    
    $descMatch = [regex]::Match(
        $body,
        "Description[:\s]+([\s\S]+?)(?=\r?\nNumbers of affected|\r?\nDevice \(GSK|\r?\nError message|\r?\nScreen shot|\r?\nLocation|\r?\nPreferred Method|$)",
        [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )
    $fields["description"] = if ($descMatch.Success) { $descMatch.Groups[1].Value.Trim() } else { "" }


    # -- TICKET URL FROM SYS_ID ---------------------------
    $sysIdMatch = [regex]::Match($htmlBody, 'sys_id=([a-f0-9]{32})')
    if ($sysIdMatch.Success) {
        $fields["ticket_url"] = "https://gsk.service-now.com/incident.do?sys_id=" + $sysIdMatch.Groups[1].Value
    } else {
        $fields["ticket_url"] = ""
    }

    return $fields
}

# -- ENSURE EDGE CDP IS RUNNING ---------------------------
function Ensure-EdgeCDP {
    try {
        Invoke-RestMethod -Uri "http://localhost:9222/json/version" -Method GET -ErrorAction Stop | Out-Null
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [CDP]  Edge already running"
    } catch {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [CDP]  Launching Edge with CDP..."
        Start-Process $EDGE_PATH -ArgumentList "--remote-debugging-port=9222", "--user-data-dir=C:\Akshat\edge_debug"
        Start-Sleep -Seconds 4
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [CDP]  Edge started"
    }
}

# -- SEND TICKET HELPER -----------------------------------
function Send-Ticket($mail) {
    $details = Parse-TicketDetails $mail.Body $mail.HTMLBody

    # -- DUPLICATE CHECK -----------------------------------
    $ticketId = $details["ticket_id"]
    if (-not $ticketId) {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [SKIP] No ticket ID found, skipping"
        return
    }
    if ($processedTickets.ContainsKey($ticketId)) {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [SKIP] $ticketId already processed, ignoring"
        return
    }
    $processedTickets[$ticketId] = $true

    # -- TOAST NOTIFICATION --------------------------------
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $notify = New-Object System.Windows.Forms.NotifyIcon
    $notify.Icon = [System.Drawing.SystemIcons]::Information
    $notify.Visible = $true
    $notify.ShowBalloonTip(3000, "GiGi Alert", "New ticket: $ticketId", [System.Windows.Forms.ToolTipIcon]::Info)
    Start-Sleep -Milliseconds 200
    $notify.Dispose()

    $payload = @{
        ticket_id   = $details["ticket_id"]
        user_name   = $details["user_name"]
        priority    = $details["priority"]
        ticket_url  = $details["ticket_url"]
        description = $details["description"]
    } | ConvertTo-Json -Depth 3

    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [NEW]  $ticketId | $($details['user_name']) | Priority: $($details['priority'])"
    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [URL]  $($details['ticket_url'])"

    try {
        $payloadBytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
        Invoke-RestMethod -Uri $GIGI_URL `
                          -Method POST `
                          -Body $payloadBytes `
                          -ContentType "application/json; charset=utf-8"
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [SENT] Ticket sent to GiGi"
    } catch {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [ERR]  Failed to send: $_"
    }
}

# -- SEND PING HELPER -------------------------------------
function Send-Ping($message) {
    try {
        $pingPayload = @{ message = $message } | ConvertTo-Json
        $pingBytes = [System.Text.Encoding]::UTF8.GetBytes($pingPayload)
        Invoke-RestMethod -Uri $STATUS_URL `
                          -Method POST `
                          -Body $pingBytes `
                          -ContentType "application/json; charset=utf-8" | Out-Null
    } catch {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [WARN] Could not reach Flask - is main.py running?"
    }
}

# -- CONNECT TO OUTLOOK -----------------------------------
Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [INIT] Connecting to Outlook..."
try {
    $outlook   = New-Object -ComObject Outlook.Application
    $namespace = $outlook.GetNamespace("MAPI")
    $inbox     = $namespace.GetDefaultFolder(6)
    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [INIT] Outlook connected"
} catch {
    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [ERR]  Could not connect to Outlook - $_"
    exit
}

# -- ENSURE EDGE CDP AT STARTUP ---------------------------
Ensure-EdgeCDP

# -- TEST MODE --------------------------------------------
if ($TEST_MODE) {
    Write-Host ""
    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [TEST] Grabbing most recent INC ticket..."

    $testMail = $inbox.Items | Where-Object {
        (
            $_.SenderName -eq "ServiceNow" -or
            $_.SenderEmailAddress -like "*service-now.com*"
        ) -and
        $_.Subject -match "INC\d+"
    } | Sort-Object ReceivedTime -Descending | Select-Object -First 1

    if ($testMail) {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [TEST] Found: $($testMail.Subject)"
        Send-Ticket $testMail
    } else {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [TEST] No INC tickets found"
    }

    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [TEST] Complete. Exiting."
    exit
}

# -- BASELINE TIME ----------------------------------------
$lastSeenTime = Get-Date
Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [GIGI] Bridge started. Watching from: $lastSeenTime"
Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [GIGI] Waiting for new INC tickets..."

# -- POLL LOOP --------------------------------------------
while ($true) {
    Start-Sleep -Seconds $POLL_INTERVAL

    Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [POLL] Checking inbox..."

    try {
        $newEmails = $inbox.Items | Where-Object {
            $_.ReceivedTime -gt $lastSeenTime -and
            (
                $_.SenderName -eq "ServiceNow" -or
                $_.SenderEmailAddress -like "*service-now.com*"
            ) -and
            $_.Subject -match "INC\d+"
        }

        $count = 0
        foreach ($mail in $newEmails) {
            $count++
            if ($mail.ReceivedTime -gt $lastSeenTime) {
                $lastSeenTime = $mail.ReceivedTime
            }
            Send-Ticket $mail
        }

        if ($count -eq 0) {
            Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [PING] No new INC tickets"
            Send-Ping "No new INC tickets"
        }

    } catch {
        Write-Host "[$( Get-Date -Format 'HH:mm:ss')] [ERR]  Poll error: $_"
    }
}