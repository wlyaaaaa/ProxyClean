#Requires -Version 5.1
BeforeAll {
    $script:root=Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $script:root 'ProxyClean.Common.psm1') -Force
    # Exercise real handlers without constructing a desktop or invoking effects.
    $tokens=$null;$errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $script:root 'ControlCenter.ps1'),[ref]$tokens,[ref]$errors)
    foreach($name in @('Get-PCElevationOptions','Invoke-PCPrimary','Show-PCInitialAction')){
        $function=$ast.Find({param($node)$node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name},$false)
        if(-not $function){throw ('Missing GUI handler: '+$name)}
        . ([scriptblock]::Create($function.Extent.Text))
    }
    function Request-PCElevation {param([string]$Action='Control')throw 'Unexpected elevation'}
    function Confirm-PCAction {param([string]$Message,[string]$Title)throw 'Unexpected confirmation'}
    function Start-PCWork {param([string]$Action,[hashtable]$Options=@{})throw 'Unexpected effect'}
    function Set-PCScreen {param([string]$Title,[string]$Message,[string]$Primary='重新检查',[string]$Intent='Inspect',[string]$Tone='good',[object[]]$Actions=@())}
}
Describe 'Guided GUI handoff keeps user intent without executing it' {
    BeforeEach {
        $script:pc=@{admin=$false;intent='Inspect';resumeAction=$null;pending=$null;
            ui=@{UndoButton=[pscustomobject]@{Visibility='Collapsed'}};
            inspection=[pscustomobject]@{view=[pscustomobject]@{blocked=$false};undo=[pscustomobject]@{available=$true}}}
        Mock Request-PCElevation {}
        Mock Confirm-PCAction {$true}
        Mock Start-PCWork {}
        Mock Set-PCScreen {}
        Mock Get-PCUndoSummary {[pscustomobject]@{available=$true;resources=@('WinInet:ProxyEnable')}}
    }
    It 'opens Control when diagnosis needs elevation' {
        $options=Get-PCElevationOptions Diagnose
        $options.ExpectedSid|Should -Be ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $options.InitialAction|Should -Be Control
        $result=(& (Join-Path $script:root 'Launch-ProxyClean.ps1') @options -PreviewLaunch)|ConvertFrom-Json
        $index=[array]::IndexOf($result.arguments,'-InitialAction')
        $result.arguments[$index+1]|Should -Be Control
        $result.elevate|Should -BeTrue;$result.side_effects|Should -BeFalse
    }
    It 'keeps a failed action when the user follows authorization guidance' {
        $script:pc.intent='Elevate';$script:pc.resumeAction='Clean'
        Invoke-PCPrimary
        Should -Invoke Request-PCElevation -Times 1 -ParameterFilter {$Action -eq 'Clean'}
        Should -Invoke Start-PCWork -Times 0
    }
    It 'requests elevation before a route undo can become a partial recovery' {
        $script:pc.intent='Undo'
        Mock Get-PCUndoSummary {[pscustomobject]@{available=$true;resources=@('WinInet:ProxyEnable','Route:12:0.0.0.0/0')}}
        Invoke-PCPrimary
        Should -Invoke Request-PCElevation -Times 1 -ParameterFilter {$Action -eq 'Undo'}
        Should -Invoke Start-PCWork -Times 0
    }
    It 'does not require elevation for ordinary current-user settings undo' {
        $script:pc.intent='Undo'
        Invoke-PCPrimary
        Should -Invoke Request-PCElevation -Times 0
        Should -Invoke Start-PCWork -Times 1 -ParameterFilter {$Action -eq 'Undo'}
    }
    It 'opens restore guidance without performing an undo' {
        Show-PCInitialAction Undo
        Should -Invoke Set-PCScreen -Times 1 -ParameterFilter {$Intent -eq 'Undo'}
        Should -Invoke Start-PCWork -Times 0
    }
    It 'opens the undo preview through the actual launcher' {
        $options=Get-PCElevationOptions Undo
        $result=(& (Join-Path $script:root 'Launch-ProxyClean.ps1') @options -PreviewLaunch)|ConvertFrom-Json
        $result.arguments|Should -Contain 'Undo'
        $result.preview_first|Should -BeTrue
        $result.side_effects|Should -BeFalse
    }
}

Describe 'One-click close executes real GUI handlers against isolated worker mocks' {
    BeforeAll {
        $tokens=$null;$errors=$null
        $ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $script:root 'ControlCenter.ps1'),[ref]$tokens,[ref]$errors)
        foreach($name in @('Start-PCDisconnect','Continue-PCDisconnect','Show-PCResult')){
            $f=$ast.Find({param($n)$n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$false)
            . ([scriptblock]::Create($f.Extent.Text))
        }
        function Add-PCLog {}
    }
    BeforeEach {
        $script:pc=@{job=$null;pending='stale';clientKey=$null;clientInstance=$null;disconnectRequested=$false;elevationAttempted=$false;admin=$false;resumeAction=$null;
            home=$false;copy=$null;ui=@{ModeBadge=[pscustomobject]@{Text=''};
                DisconnectClients=[pscustomobject]@{ItemsSource=@();SelectedIndex=0;SelectedItem=$null};ClientPickerPanel=[pscustomobject]@{Visibility='Collapsed'};
                CopyButton=[pscustomobject]@{IsEnabled=$false};DetailsText=[pscustomobject]@{Text=''};Headline=[pscustomobject]@{Text=''};Explanation=[pscustomobject]@{Text=''}}}
        Mock Start-PCWork {}
        Mock Request-PCElevation {}
        Mock Set-PCScreen {}
        Mock Confirm-PCAction {throw 'No second in-app confirmation belongs in a close request'}
    }
    It 'a single click records close intent and queues a read-only preview' {
        Start-PCDisconnect
        $script:pc.disconnectRequested|Should -BeTrue
        $script:pc.pending|Should -BeNullOrEmpty
        Should -Invoke Start-PCWork -Times 1 -ParameterFilter {$Action -eq 'DisconnectPreview'}
        Should -Invoke Confirm-PCAction -Times 0
    }
    It 'continues a verified preview without another user action' {
        Start-PCDisconnect -SelectedClient clash-verge
        Continue-PCDisconnect ([pscustomobject]@{status='client_preview';plan=[pscustomobject]@{key='clash-verge'}})|Should -BeTrue
        Should -Invoke Start-PCWork -Times 1 -ParameterFilter {$Action -eq 'Disconnect' -and $Options.Plan.key -eq 'clash-verge'}
        $script:pc.disconnectRequested|Should -BeFalse
    }
    It 'ignores a second click while work is running' {
        $script:pc.job=@{action='Disconnect'}
        Start-PCDisconnect
        Should -Invoke Start-PCWork -Times 0
    }
    It 'does not apply a preview opened without explicit close intent' {
        Continue-PCDisconnect ([pscustomobject]@{status='client_preview';plan=[pscustomobject]@{key='clash-verge'}})|Should -BeFalse
        Should -Invoke Start-PCWork -Times 0
    }
    It 'binds UAC continuation to the original client and process instance' {
        Start-PCDisconnect -SelectedClient clash-verge
        Continue-PCDisconnect ([pscustomobject]@{status='client_needs_admin';key='clash-verge';instance=('a'*64)})|Should -BeTrue
        $o=Get-PCElevationOptions Disconnect
        $o.ResumeDisconnect|Should -BeTrue;$o.ExpectedClientInstance|Should -Be ('a'*64);$o.ClientKey|Should -Be clash-verge
        Should -Invoke Request-PCElevation -Times 1 -ParameterFilter {$Action -eq 'Disconnect'}
        $launch=(& (Join-Path $script:root 'Launch-ProxyClean.ps1') @o -PreviewLaunch)|ConvertFrom-Json
        $launch.arguments|Should -Contain '-ResumeDisconnect';$launch.preview_first|Should -BeFalse;$launch.side_effects|Should -BeFalse
    }
    It 'stops instead of looping when authorization remains insufficient' {
        $script:pc.disconnectRequested=$true;$script:pc.elevationAttempted=$true
        Continue-PCDisconnect ([pscustomobject]@{status='client_needs_admin'})|Should -BeTrue
        Should -Invoke Request-PCElevation -Times 0
        Should -Invoke Start-PCWork -Times 0
        $script:pc.disconnectRequested|Should -BeFalse
    }
    It 'does not close all clients when a choice is required' {
        $script:pc.disconnectRequested=$true
        Continue-PCDisconnect ([pscustomobject]@{status='choose_client'})|Should -BeFalse
        Should -Invoke Start-PCWork -Times 0
    }
    It 'shows the real client chooser without selecting or closing either client' {
        $script:pc.disconnectRequested=$true
        Mock Set-PCScreen {param($Title,$Message,$Primary,$Intent)$script:pc.intent=$Intent}
        $choices=@([pscustomobject]@{key='clash-verge';label='Clash Verge'},[pscustomobject]@{key='flyingbird';label='飞鸟'})
        Show-PCResult ([pscustomobject]@{status='choose_client';clients=$choices})
        $script:pc.intent|Should -Be ChooseClient
        $script:pc.ui.ClientPickerPanel.Visibility|Should -Be Visible
        $script:pc.ui.DisconnectClients.ItemsSource.Count|Should -Be 2
        $script:pc.ui.DisconnectClients.SelectedIndex|Should -Be -1
        Invoke-PCPrimary
        Should -Invoke Start-PCWork -Times 0
        $script:pc.ui.DisconnectClients.SelectedItem=$choices[1]
        Invoke-PCPrimary
        Should -Invoke Start-PCWork -Times 1 -ParameterFilter {$Action -eq 'DisconnectPreview' -and $Options.ClientKey -eq 'flyingbird'}
    }
    It 'starts a new home close with a fresh choice after a previous selection' {
        $script:pc.clientKey='clash-verge'
        Start-PCDisconnect
        $script:pc.clientKey|Should -BeNullOrEmpty
        Should -Invoke Start-PCWork -Times 1 -ParameterFilter {$Action -eq 'DisconnectPreview' -and -not $Options.ClientKey}
    }
    It 'clears retained intent when discovery fails' {
        $script:pc.disconnectRequested=$true
        Continue-PCDisconnect ([pscustomobject]@{status='failed'})|Should -BeFalse
        $script:pc.disconnectRequested|Should -BeFalse
        Should -Invoke Start-PCWork -Times 0
    }
    It 'rejects an incomplete UAC-resume command before any launch' {
        {& (Join-Path $script:root 'Launch-ProxyClean.ps1') -InitialAction Disconnect -ResumeDisconnect -Elevated -PreviewLaunch}|Should -Throw '*Invalid client disconnect continuation*'
    }
}
