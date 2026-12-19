<#
    .SYNOPSIS
    Builds the XML of a Windows toast notification with a title, a message and, optionally, a
    file that opens when the toast is clicked.

    .DESCRIPTION
    Every value is XML-escaped, so a job name or path can never break or extend the markup.
    The click target uses protocol activation with a file:// URI, which opens the file in its
    default application (Notepad for a .log).

    .PARAMETER Title
    First, bold line.

    .PARAMETER Message
    Second line.

    .PARAMETER OpenFile
    Optional full path of a file to open when the toast is clicked.

    .OUTPUTS
    [System.String] Toast XML.
#>
function New-TamiasToastXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [string]$OpenFile
    )

    $launch = ''
    if (-not [string]::IsNullOrWhiteSpace($OpenFile)) {
        # System.Uri turns 'C:\My Logs\run.log' into 'file:///C:/My%20Logs/run.log'
        $uri = (New-Object System.Uri($OpenFile)).AbsoluteUri
        $launch = ' activationType="protocol" launch="{0}"' -f [System.Security.SecurityElement]::Escape($uri)
    }

    # SecurityElement.Escape replaces & < > " ' with XML entities, so no value can close a tag
    return ('<toast{0}><visual><binding template="ToastGeneric"><text>{1}</text><text>{2}</text></binding></visual></toast>' -f `
            $launch, [System.Security.SecurityElement]::Escape($Title), [System.Security.SecurityElement]::Escape($Message))
}

<#
    .SYNOPSIS
    Shows a Windows toast notification for the current user; never throws.

    .DESCRIPTION
    Uses the Windows Runtime notification API, which Windows PowerShell 5.1 can load directly,
    under Windows PowerShell's own application id - no installation, no admin rights. A
    notification is a courtesy on top of the task's exit code, so any failure (no desktop
    session, notifications disabled by policy, Focus Assist) only produces a warning.

    .PARAMETER Title
    First, bold line.

    .PARAMETER Message
    Second line.

    .PARAMETER OpenFile
    Optional full path of a file to open when the toast is clicked.

    .OUTPUTS
    [System.Boolean] $true when the toast was handed to Windows.
#>
function Show-TamiasToast {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Title,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [string]$OpenFile
    )

    # Windows only shows toasts for a registered application id (AppUserModelID). Windows
    # PowerShell's own id is always registered, so no installation is needed; the GUID is the
    # "System32 folder" known-folder id that this path is relative to.
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $toastXml = New-TamiasToastXml -Title $Title -Message $Message -OpenFile $OpenFile
        # Mentioning a Windows Runtime type in this form makes PowerShell 5.1 load it; the types
        # are not available until then
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $document = New-Object Windows.Data.Xml.Dom.XmlDocument
        $document.LoadXml($toastXml)
        $toast = [Windows.UI.Notifications.ToastNotification]::new($document)
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
        return $true
    }
    catch {
        Write-Warning "[Tamias] Could not show a Windows notification ($($_.Exception.Message))."
        return $false
    }
}

<#
    .SYNOPSIS
    Tells the user, with a toast, that a scheduled job failed or saved an incomplete snapshot.

    .PARAMETER Kind
    Failed or Incomplete.

    .PARAMETER JobName
    The scheduled job's name.

    .PARAMETER LogFile
    The run's transcript, opened when the toast is clicked.
#>
function Show-TamiasJobNotification {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Failed', 'Incomplete')]
        [string]$Kind,

        [Parameter(Mandatory = $true)]
        [string]$JobName,

        [Parameter(Mandatory = $false)]
        [string]$LogFile
    )

    if ($Kind -eq 'Failed') {
        $title = "Tamias: backup job '$JobName' failed"
        $message = 'Your files were not backed up as scheduled. Click to open the log.'
    } else {
        $title = "Tamias: backup job '$JobName' is incomplete"
        $message = 'The snapshot was saved, but some files could not be read. Click to open the log.'
    }
    return (Show-TamiasToast -Title $title -Message $message -OpenFile $LogFile)
}
