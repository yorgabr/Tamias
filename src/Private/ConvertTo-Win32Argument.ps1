<#
    .SYNOPSIS
    Quotes a single command-line argument following the Win32 CommandLineToArgvW rules.

    .DESCRIPTION
    Windows PowerShell 5.1 runs on .NET Framework, where ProcessStartInfo has no ArgumentList
    property; arguments must be passed as one pre-escaped string. This helper produces a token
    that the receiving process (restic, a Go binary using the standard MSVCRT parsing rules)
    decodes back to exactly the original value - including paths with spaces, embedded double
    quotes, empty strings and trailing backslashes such as "C:\My Docs\".

    The rules being reproduced (how the C runtime splits a command line into argv):
      - an argument containing a space or tab must be wrapped in double quotes;
      - a literal double quote inside it is written as \";
      - backslashes are literal EXCEPT right before a double quote, where each one must be
        doubled - so a value ending in a backslash needs that backslash doubled, or it would
        escape the closing quote and swallow the rest of the command line.

    Examples:  backup -> backup    C:\My Docs\ -> "C:\My Docs\\"    a"b -> "a\"b"

    .PARAMETER Value
    The raw argument value to quote.

    .OUTPUTS
    [System.String] The argument, quoted and escaped only when necessary.
#>
function ConvertTo-Win32Argument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Value
    )

    # Tokens without whitespace or quotes need no escaping at all
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') {
        return $Value
    }

    # Backslashes are only special right before a double quote: double them there and
    # escape the quote itself; then double any trailing backslashes so they cannot escape
    # the closing quote added below
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}
