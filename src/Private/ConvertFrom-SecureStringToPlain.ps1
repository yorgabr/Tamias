<#
    .SYNOPSIS
    Converts a SecureString to a plain-text string for the brief instant a downstream API
    (here: a child process's environment block) requires plain text.

    .DESCRIPTION
    .NET strings are immutable and cannot be reliably zeroed once created, so this is not a
    complete secrecy guarantee - but it avoids holding the secret in plain text for the entire
    session lifetime, keeps the marshaling in one reviewed location, and always frees the
    unmanaged BSTR buffer used during conversion (which CAN be zeroed) via a try/finally.

    .PARAMETER SecureValue
    The SecureString to convert.

    .OUTPUTS
    [System.String] Plain-text representation of the secure value.
#>
function ConvertFrom-SecureStringToPlain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Security.SecureString]$SecureValue
    )

    # SecureStringToBSTR decrypts the value into a block of unmanaged memory (a BSTR) and
    # returns a pointer to it; PtrToStringBSTR then copies that block into a normal string
    $bstrPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureValue)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstrPtr)
    }
    finally {
        # Zero and free the unmanaged buffer immediately; this is the one part of the
        # conversion that CAN be reliably wiped from memory
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstrPtr)
    }
}
