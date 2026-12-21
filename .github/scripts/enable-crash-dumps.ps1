# Turn on Windows Error Reporting's LocalDumps for the programs a job runs
# (task #158), so a native crash in vspipe leaves a minidump that
# print-crash-reports.py analyses with cdb and the workflow uploads. Without
# it a crash is only "exit -1073741819" (0xC0000005) in the test output, with
# nothing that names the plugin.
#
# Usage: enable-crash-dumps.ps1 <dump directory>
# Writes HKLM\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps\<exe>
# for each program (needs admin, which hosted runners have) and exports
# VAPOURBOX_DUMP_DIR for later steps. Diagnostic only: never fails the job.
param([Parameter(Mandatory = $true)][string]$DumpDir)

$ErrorActionPreference = 'Continue'
try {
    New-Item -ItemType Directory -Force -Path $DumpDir | Out-Null
    $base = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting\LocalDumps'
    foreach ($exe in 'vspipe.exe', 'vapourbox-worker.exe', 'python.exe') {
        $key = Join-Path $base $exe
        New-Item -Path $key -Force | Out-Null
        New-ItemProperty -Path $key -Name DumpFolder -PropertyType ExpandString -Value $DumpDir -Force | Out-Null
        # 0 = custom: a minidump with every thread's stack, the faulting
        # memory and the module list (CustomDumpFlags 0x1065:
        # WithDataSegs 0x1 | WithHandleData 0x4 | WithUnloadedModules 0x20 |
        # WithIndirectlyReferencedMemory 0x40 | WithThreadInfo 0x1000), a few
        # MB where a full dump of a vspipe holding frames is hundreds. Never
        # add WithFullMemory (0x2).
        New-ItemProperty -Path $key -Name DumpType -PropertyType DWord -Value 0 -Force | Out-Null
        New-ItemProperty -Path $key -Name CustomDumpFlags -PropertyType DWord -Value 0x1065 -Force | Out-Null
        New-ItemProperty -Path $key -Name DumpCount -PropertyType DWord -Value 10 -Force | Out-Null
    }
    # WER must not queue the report or show a dialog instead of writing it.
    $wer = 'HKLM:\SOFTWARE\Microsoft\Windows\Windows Error Reporting'
    New-ItemProperty -Path $wer -Name DontShowUI -PropertyType DWord -Value 1 -Force | Out-Null
    if ($env:GITHUB_ENV) { "VAPOURBOX_DUMP_DIR=$DumpDir" | Out-File -FilePath $env:GITHUB_ENV -Append -Encoding utf8 }
    Write-Host "LocalDumps on for vspipe.exe, vapourbox-worker.exe, python.exe -> $DumpDir"
    # Setting the keys proves nothing (task #192): say what could still stop a
    # dump, then crash a process on purpose and look for its dump.
    Get-ItemProperty $wer | Select-Object Disabled, DontShowUI, ForceQueue, DefaultConsent | Format-List | Out-String | Write-Host
    Get-Service WerSvc -ErrorAction SilentlyContinue | Select-Object Status, StartType | Format-List | Out-String | Write-Host
    python (Join-Path $PSScriptRoot 'check-crash-dumps.py') $DumpDir
} catch {
    Write-Host "::warning::could not turn on crash dumps: $_"
}
exit 0
