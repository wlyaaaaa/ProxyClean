#Requires -Version 5.1
[CmdletBinding()]
param([switch]$SelfTest,[switch]$AsJson,[switch]$SmokeTest,
    [ValidateSet('Control','Clean','Undo','Disconnect')][string]$InitialAction='Control',
    [string]$ClientKey,[string]$ExpectedSid,[string]$ExpectedClientInstance,[switch]$ResumeDisconnect)
$ErrorActionPreference='Stop'

$window=$null;$detailsWindow=$null
$script:pc=@{ui=@{};job=$null;inspection=$null;pending=$null;intent='Inspect';copy=$null;closing=$false;ticks=0;admin=$false;initial=$false;lastMessage='';resumeAction=$null;clientKey=$ClientKey;disconnectRequested=[bool]$ResumeDisconnect;clientInstance=$ExpectedClientInstance;elevationAttempted=[bool]$ResumeDisconnect;home=$false}
function Set-PCScreen {
    param([string]$Title,[string]$Message,[string]$Primary='返回首页',[string]$Intent='Home',[string]$Tone='good',[object[]]$Actions=@())
    $pc.home=$false
    $pc.ui.Headline.Text=$Title;$pc.ui.Explanation.Text=$Message
    $pc.ui.Primary.Content=$Primary;$pc.intent=$Intent;$pc.ui.ActionItems.ItemsSource=@($Actions)
    $pc.ui.Eyebrow.Text=switch($Tone){'warning'{'下一步'}'error'{'需要处理'}default{'处理结果'}}
    $pc.ui.Hero.Background=[Windows.Media.BrushConverter]::new().ConvertFromString($(if($Tone -eq 'error'){'#FFF7F2'}else{'#F1FAF5'}))
    $pc.ui.DisconnectButton.Visibility='Collapsed';$pc.ui.ClientPickerPanel.Visibility='Collapsed'
    $pc.ui.HomeButton.Visibility=if($Intent -eq 'Home'){'Collapsed'}else{'Visible'}
}
function Show-PCHome {
    if(-not $pc.inspection){Start-PCWork Inspect;return}
    $r=$pc.inspection;$v=$r.view
    if($v.blocked){Set-PCScreen $v.title $v.message $v.primary $v.intent 'warning';return}
    $message=if($v.change_count){'发现 '+$v.change_count+' 项可修复设置。点击下面的绿色按钮，先查看修复范围。'}elseif($v.tone -eq 'warning'){'部分状态未能确认。上不了网时，点击下面的绿色按钮继续检查。'}else{'没有发现失效的代理设置。能正常上网就不用操作。'}
    Set-PCScreen $r.proxy_summary $message '检查并修复上网问题' 'Diagnose'
    $pc.home=$true;$pc.ui.Eyebrow.Text='当前状态';$pc.ui.HomeButton.Visibility='Collapsed';$pc.ui.DisconnectButton.Visibility='Visible'
    $pc.ui.UndoButton.Visibility=if($r.undo.available){'Visible'}else{'Collapsed'}
    $pc.ui.CurrentStage.Text='打开程序只检查状态，不会自动修改网络。'
}
function Add-PCLog {
    param([string]$Message)
    $pc.lastMessage=$Message
    [void]$pc.ui.ProcessLog.Items.Add(((Get-Date -Format 'HH:mm:ss')+'  '+$Message))
    if($pc.ui.ProcessLog.Items.Count -gt 80){$pc.ui.ProcessLog.Items.RemoveAt(0)}
    $pc.ui.CurrentStage.Text=$Message
}
function Set-PCBusy {
    param([bool]$Busy,[bool]$ReadOnly=$false)
    foreach($name in @('Primary','DisconnectButton','UndoButton','HomeButton')){$pc.ui[$name].IsEnabled=-not $Busy}
    $pc.ui.Progress.Visibility=if($Busy){'Visible'}else{'Collapsed'};$pc.ui.Progress.IsIndeterminate=$Busy
    $pc.ui.CancelButton.Visibility=if($Busy -and $ReadOnly){'Visible'}else{'Collapsed'};$pc.ui.CancelButton.IsEnabled=$true
}
function Start-PCWork {
    param([string]$Action,[hashtable]$Options=@{})
    if($pc.job){return}
    if($detailsWindow -and $detailsWindow.IsVisible){$detailsWindow.Hide()}
    $pc.home=$false;$pc.ui.DisconnectButton.Visibility='Collapsed';$pc.ui.ClientPickerPanel.Visibility='Collapsed'
    $pc.ui.HomeButton.Visibility='Collapsed';$pc.ui.UndoButton.Visibility='Collapsed'
    $pc.resumeAction=switch($Action){
        {$_ -in @('DisconnectPreview','Disconnect')}{'Disconnect'}
        'Repair'{'Clean'}
        'Inspect'{'Control'}
        default{$Action}
    }
    $pc.ui.PageScroll.ScrollToTop()
    $readOnly=$Action -in @('Inspect','Diagnose','DisconnectPreview')
    $queue=[Collections.Concurrent.ConcurrentQueue[object]]::new()
    $control=[hashtable]::Synchronized(@{cancel=$false;readOnly=$readOnly})
    $worker=[PowerShell]::Create()
    $runspace=[RunspaceFactory]::CreateRunspace();$runspace.ApartmentState='STA';$runspace.ThreadOptions='ReuseThread';$runspace.Open();$worker.Runspace=$runspace
    $body={param($Root,$Action,$Options,$Queue,$Control)
        $ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue'
        Import-Module (Join-Path $Root 'ProxyClean.Common.psm1') -Force
        $progress={param($Stage,$Message)
            if($Control.cancel -and $Control.readOnly){throw 'PC_CANCELLED'}
            $Queue.Enqueue([pscustomobject]@{stage=$Stage;message=$Message})
        }.GetNewClosure()
        try{
            $result=Invoke-PCWorkflow -Action $Action @Options -Progress $progress -Confirm:$false
            if($Control.cancel -and $Control.readOnly){[pscustomobject]@{action=$Action;status='cancelled';message='检查已取消，没有修改网络设置。'}}else{$result}
        }catch{[pscustomobject]@{action=$Action;status='failed';message=ConvertTo-PCFriendlyError $_;error_type=$_.Exception.GetType().FullName}}
    }
    [void]$worker.AddScript($body.ToString()).AddArgument($PSScriptRoot).AddArgument($Action).AddArgument($Options).AddArgument($queue).AddArgument($control)
    $pc.pending=$null;$pc.intent='Inspect';$pc.ui.ActionItems.ItemsSource=@();$pc.ui.ProcessLog.Items.Clear()
    $pc.ui.Primary.Content='正在处理…';$pc.ui.Eyebrow.Text=if($readOnly){'只读检查'}else{'正在执行你确认的操作'}
    $pc.ui.Headline.Text=switch($Action){'Inspect'{'正在检查代理设置'}'Diagnose'{'正在检查上网问题'}'DisconnectPreview'{'正在确认要关闭的代理'}default{'正在处理你确认的操作'}}
    $pc.ui.Explanation.Text=if($readOnly){'本次只读取状态，不会修改网络设置。'}else{'窗口会显示实际执行步骤。修改与恢复过程中不会强行中断。'}
    Set-PCBusy $true $readOnly;Add-PCLog '正在准备…'
    try{
        $async=$worker.BeginInvoke()
        $pc.job=@{worker=$worker;runspace=$runspace;async=$async;queue=$queue;control=$control;watch=[Diagnostics.Stopwatch]::StartNew();action=$Action;readOnly=$readOnly}
    }catch{$worker.Dispose();$runspace.Dispose();Set-PCBusy $false;Set-PCScreen '操作未启动' (ConvertTo-PCFriendlyError $_) -Tone error}
}
function Start-PCDisconnect {
    param([string]$SelectedClient)
    if($pc.job){return}
    $pc.clientKey=$SelectedClient;$pc.clientInstance=$null;$pc.pending=$null;$pc.resumeAction='Disconnect'
    $pc.disconnectRequested=$true;$pc.elevationAttempted=$false
    Start-PCWork DisconnectPreview @{ClientKey=$pc.clientKey}
}
function Continue-PCDisconnect {
    param($Result)
    if($Result.status -notin @('client_needs_admin','client_preview','choose_client','no_client','failed','cancelled')){return $false}
    $transition=Get-PCDisconnectTransition $Result.status ([bool]$pc.disconnectRequested) ([bool]$pc.admin) ([bool]$pc.elevationAttempted)
    switch($transition){
        'elevate'{
            $pc.clientKey=$Result.key;$pc.clientInstance=$Result.instance
            $pc.elevationAttempted=$true
            Request-PCElevation Disconnect
            return $true
        }
        'apply'{
            $pc.clientKey=$Result.plan.key;$pc.disconnectRequested=$false
            Start-PCWork Disconnect @{Plan=$Result.plan}
            return $true
        }
        'permission_failed'{
            $pc.disconnectRequested=$false
            Set-PCScreen '未取得关闭所需权限' '本次没有重复申请授权，也没有根据不完整状态继续关闭。' -Tone warning
            return $true
        }
        'stop'{$pc.disconnectRequested=$false}
    }
    return $false
}
function Get-PCElevationOptions {
    param([string]$Action='Control')
    $launch=@{Action='Control';Elevated=$true;InitialAction=$Action;ExpectedSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
    if($Action -eq 'Diagnose'){$launch.InitialAction='Control'}
    if($pc.clientKey){$launch.ClientKey=$pc.clientKey}
    if($Action -eq 'Disconnect' -and $pc.disconnectRequested){$launch.ResumeDisconnect=$true;$launch.ExpectedClientInstance=$pc.clientInstance}
    return $launch
}
function Request-PCElevation {
    param([string]$Action='Control')
    try{
        $launch=Get-PCElevationOptions $Action
        & (Join-Path $PSScriptRoot 'Launch-ProxyClean.ps1') @launch
        Add-PCLog $(if($launch.ResumeDisconnect){'授权后将核验同一客户端，并继续本次关闭。'}else{'已请求管理员窗口。新窗口会重新检查，不会自动执行修改。'})
        $window.Close()
    }catch{$pc.disconnectRequested=$false;Set-PCScreen '没有取得管理员权限' '你取消了授权，或 Windows 未能打开管理员窗口。当前没有因此修改设置。';Add-PCLog '授权未完成，原窗口仍可使用。'}
}
function Confirm-PCAction {
    param([string]$Message,[string]$Title='确认操作')
    return [Windows.MessageBox]::Show($window,$Message,$Title,'YesNo','Warning','No') -eq 'Yes'
}
function Show-PCResult {
    param($Result)
    $pc.ui.ModeBadge.Text=if($pc.admin){'管理员窗口'}else{'本机检查'}
    if(Continue-PCDisconnect $Result){return}
    switch($Result.status){
        'inspected'{
            $pc.inspection=$Result;$pc.pending=$Result.plan
            $pc.ui.DetailsText.Text=$Result.details
            $pc.copy=[pscustomobject]@{snapshot=$Result.snapshot;clients=$Result.clients;plan=ConvertTo-PCPublicPlan $Result.plan;undo=$Result.undo}|ConvertTo-Json -Depth 14
            Show-PCHome
        }
        'diagnosed'{
            Show-PCResult $Result.inspection
            $v=$Result.inspection.view
            if($v.blocked){return}
            if($Result.connectivity.status -eq 'paths_diagnosed'){
                $rows=@(Format-PCNetworkPaths $Result.connectivity)
                $pc.ui.DetailsText.Text+="`r`n`r`n"+($rows -join "`r`n")
                $pc.copy=[pscustomobject]@{snapshot=$Result.inspection.snapshot;connectivity=$Result.connectivity}|ConvertTo-Json -Depth 14
                $pc.ui.CopyButton.IsEnabled=$true
                if($v.change_count){Set-PCScreen $v.title '将只修复已列出的失效设置。各网站与路径的检查结果独立显示，确认后才修改。' '开始修复' 'Repair' 'warning' @($v.actions+$rows)}
                else{Set-PCScreen '各网站与联网路径已分别检查' '下面是这次的分项结果。跳过显式代理仍可能经过 TUN；有网页响应也不代表该网站或 AI 功能都正常。' -Tone warning -Actions $rows}
                return
            }
            if($v.change_count){
                Set-PCScreen $v.title '将修复下面这些失效设置，不会关闭正在使用的代理。确认后保存原设置、修复并自动核验。' '开始修复' 'Repair' 'warning' $v.actions
                if($v.requires_admin -and -not $pc.admin){$pc.ui.Primary.Content='授权后继续修复'}
            }elseif($Result.connectivity.status -eq 'http_reachable'){
                $title=if($v.tone -eq 'warning'){'测试网页可连接，部分设置未确认'}else{'没有发现代理故障，测试网页可连接'}
                Set-PCScreen $title '没有修改网络设置。个别网站或应用仍有问题时，不需要反复清理代理。'
            }else{Set-PCScreen '没有找到可自动修复的代理问题' (Get-PCConnectivityFailureMessage $Result.connectivity) -Tone warning}
        }
        'choose_client'{
            $pc.ui.DisconnectClients.ItemsSource=@($Result.clients);$pc.ui.DisconnectClients.SelectedIndex=-1
            Set-PCScreen '当前运行了多个代理' '请选择要关闭的客户端，其他客户端会保留。关闭会自动处理退出与残留。' '关闭所选代理' 'ChooseClient' 'warning'
            $pc.ui.ClientPickerPanel.Visibility='Visible'
        }
        'client_needs_admin'{
            $pc.clientKey=$Result.key;$pc.clientInstance=$Result.instance;$pc.resumeAction='Disconnect'
            Request-PCElevation 'Disconnect'
        }
        'client_preview'{
            $pc.pending=$Result.plan;$pc.clientKey=$Result.plan.key
            $label=$Result.plan.label
            Set-PCScreen ('关闭'+$label+'，恢复普通上网') '点击关闭后先请求正常退出，超时自动处理已核验的残留进程，并恢复下次启动所需的辅助服务。不会关闭其他代理或重启网卡。' ('关闭'+$label) 'Disconnect' 'warning' @($Result.actions)
            $pc.copy=$Result.public|ConvertTo-Json -Depth 8
        }
        'client_still_running'{
            $pc.clientKey=$Result.key
            Set-PCScreen ($Result.label+'仍未完全退出') '已完成本次自动退出尝试，但客户端可能重新启动，或端口被其他程序占用。没有继续清理仍在使用的设置；已保留客户端下次启动所需的辅助服务。' -Tone warning
        }
        'client_settings_incomplete'{
            $label=$Result.label
            Set-PCScreen ($label+'已退出，设置尚未处理完') '请继续检查失效代理设置。已结束的进程不会自动重启，未确认的配置不会被覆盖。' '检查并修复上网问题' 'Diagnose' 'warning'
            if($Result.settings.status -eq 'recovery_required'){Set-PCScreen '代理已退出，部分设置需要恢复' '请先恢复本次未完成的修改，再继续检查。' '恢复上次修改' 'Undo' 'error'}
        }
        'client_closed'{
            $remaining=@($Result.remaining)
            $message=if($remaining.Count){($remaining -join '；')+'。已保留这些设置，尚不能确认已恢复普通上网。'}elseif($Result.connectivity.status -eq 'http_reachable'){'客户端已退出，相关代理引用已清理，基础网页测试通过。已打开的应用可能需要重新打开。'}else{'客户端已退出，相关代理引用已处理。'+(Get-PCConnectivityFailureMessage $Result.connectivity)}
            Set-PCScreen ('已关闭'+$Result.label) $message -Tone $(if($remaining.Count -or $Result.connectivity.status -ne 'http_reachable'){'warning'}else{'good'})
            if($Result.settings.status -eq 'applied'){$pc.ui.UndoButton.Visibility='Visible'}
        }
        'no_client'{
            $p=$Result.snapshot.system_proxy
            if($p.enabled -or $p.pac_configured -or @($Result.snapshot.tun_routes).Count){Set-PCScreen '没有找到可直接退出的客户端' '仍检测到代理设置。先检查是否有失效配置；有效的远程代理、自动代理脚本和未识别的隧道不会直接删除。' '检查并修复上网问题' 'Diagnose' 'warning'}
            else{Set-PCScreen '没有发现正在运行的代理客户端' 'Windows 手动代理未开启。本次没有修改设置；这不等于已验证所有应用的联网状态。'}
        }
        'applied'{
            $count=Get-PCValue $Result.configuration 'changed' 0
            $message=if($Result.connectivity.status -eq 'http_reachable'){'设置已核验，基础网页测试通过。已打开的应用可能需要重新打开。'}else{'设置已修复。'+(Get-PCConnectivityFailureMessage $Result.connectivity)}
            if($Result.notification -and -not $Result.notification.wininet_notified){$message+=' Windows 通知未确认送达，但设置已经保存。'}
            Set-PCScreen ("已修复 $count 项设置") $message
            $pc.ui.UndoButton.Visibility='Visible'
        }
        'no_changes'{Set-PCScreen '没有需要修改的设置' '没有写入配置，也没有刷新缓存。'}
        'plan_changed'{Set-PCScreen '情况已变化，未继续清理' $Result.configuration.message -Tone warning}
        'failed_rolled_back'{$pc.ui.UndoButton.Visibility='Collapsed';Set-PCScreen '修改未完成，本次改动已恢复' '操作过程中发现变化或写入失败。已经恢复本次改动，请重新检查后再决定。' -Tone warning}
        'recovery_required'{Set-PCScreen '部分设置还需要恢复' '没有覆盖其他程序后续修改的设置。请查看详情，并尝试恢复上次修改。' '恢复上次修改' 'Undo' 'error';$pc.ui.UndoButton.Visibility='Collapsed'}
        'recovered'{Set-PCScreen '已恢复上次修改的设置' '只恢复了仍属于上次操作的设置。没有重启已结束的进程，也不代表网络一定恢复。';$pc.ui.UndoButton.Visibility='Collapsed'}
        'nothing_to_undo'{Set-PCScreen '没有可恢复的修改' '尚无修改记录，或上次修改已经恢复。';$pc.ui.UndoButton.Visibility='Collapsed'}
        'incomplete'{Set-PCScreen '操作没有完整完成' '部分程序未能结束、重新启动了，或关联设置未处理完。没有把局部完成当成全部成功，请重新检查。' -Tone error}
        'cancelled'{Set-PCScreen '检查已取消' '没有修改网络设置。点击重新检查即可继续。'}
        'failed'{
            Set-PCScreen '操作没有完成' $Result.message -Tone error
            if($Result.message -match '管理员' -and -not $pc.admin){$pc.ui.Primary.Content='授权后继续';$pc.intent='Elevate'}
        }
        default{Set-PCScreen '操作已结束' '请重新检查当前设置，再决定下一步。'}
    }
    if($Result.status -notin @('inspected','diagnosed','client_preview')){
        if($Result.status -eq 'client_still_running'){$pc.copy=[pscustomobject]@{status=$Result.status;message=$Result.message;client=ConvertTo-PCPublicClientPlan $Result.previous_plan}|ConvertTo-Json -Depth 10}
        else{$pc.copy=$Result|ConvertTo-Json -Depth 14}
        $pc.ui.DetailsText.Text=$pc.ui.Headline.Text+"`r`n"+$pc.ui.Explanation.Text
        $operation=Get-PCValue $Result 'operation' (Get-PCValue $Result 'configuration')
        $remaining=@(Get-PCValue $operation 'remaining' @())
        if($remaining.Count){$pc.ui.DetailsText.Text+="`r`n`r`n尚需处理：`r`n"+($remaining -join "`r`n")}
        if(Get-PCValue $Result 'error_type'){$pc.ui.DetailsText.Text+="`r`n错误类型："+$Result.error_type}
    }
    $pc.ui.CopyButton.IsEnabled=[bool]$pc.copy
    if(-not $pc.home){Add-PCLog $pc.ui.Headline.Text}
}
function Invoke-PCPrimary {
    switch($pc.intent){
        'Home'{$pc.disconnectRequested=$false;Start-PCWork Inspect}
        'ChooseClient'{
            $selected=$pc.ui.DisconnectClients.SelectedItem
            if(-not $selected){$pc.ui.Explanation.Text='请先选择要关闭的客户端。其他客户端会保留。';return}
            Start-PCDisconnect -SelectedClient $selected.key
        }
        'Disconnect'{
            if(-not $pc.pending){Start-PCDisconnect -SelectedClient $pc.clientKey;return}
            Start-PCWork $pc.intent @{Plan=$pc.pending}
        }
        'Repair'{
            if(-not $pc.pending){Start-PCWork Inspect;return}
            if(-not $pc.admin -and @($pc.pending.steps|Where-Object kind -eq 'Route').Count){Request-PCElevation 'Clean';return}
            Start-PCWork Repair @{Plan=$pc.pending}
        }
        'Undo'{
            try{$undo=Get-PCUndoSummary}catch{Set-PCScreen '无法读取恢复记录' (ConvertTo-PCFriendlyError $_) -Tone error;return}
            if(-not $pc.admin -and @($undo.resources|Where-Object{$_ -like 'Route:*'}).Count){Request-PCElevation 'Undo';return}
            if(Confirm-PCAction '只恢复上次修改中仍未被其他程序改动的设置。不会重启已经结束的程序。继续？' '恢复上次修改'){Start-PCWork Undo}
        }
        'Elevate'{if($pc.resumeAction -eq 'Disconnect'){$pc.disconnectRequested=$true};Request-PCElevation $(if($pc.resumeAction){$pc.resumeAction}else{'Control'})}
        default{Start-PCWork $pc.intent}
    }
}
function Show-PCInitialAction {
    param([string]$Action)
    if($pc.inspection.view.blocked){return}
    switch($Action){
        'Disconnect'{Start-PCWork DisconnectPreview @{ClientKey=$pc.clientKey;ExpectedClientInstance=$pc.clientInstance}}
        'Clean'{Start-PCWork Diagnose}
        'Undo'{
            $pc.ui.UndoButton.Visibility='Collapsed'
            if($pc.inspection.undo.available){Set-PCScreen '准备恢复上次修改' '会先确认恢复范围，只恢复仍属于上次操作的设置。不会重新启动已结束的程序。' '恢复上次修改' 'Undo'}
            else{Set-PCScreen '没有可恢复的修改' '尚无修改记录，或上次修改已经恢复。'}
        }

    }
}
try{
    if(-not $AsJson){Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase}
    Import-Module (Join-Path $PSScriptRoot 'ProxyClean.Common.psm1') -Force
    if($AsJson){ConvertTo-PCPublicSnapshot (Get-PCSnapshot)|ConvertTo-Json -Depth 12;return}
    $pc.admin=Test-PCAdministrator
    if($ResumeDisconnect -and ($InitialAction -ne 'Disconnect' -or -not $ClientKey -or -not $ExpectedSid -or $ExpectedClientInstance -cnotmatch '^[a-f0-9]{64}$' -or -not $pc.admin)){throw 'Invalid client disconnect continuation.'}
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    if($ExpectedSid -and $ExpectedSid -ne $sid){throw '启动账户发生变化。请用原 Windows 账户授权，避免修改其他用户的代理设置。'}
    $reader=[Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'ControlCenter.xaml'))
    try{$window=[Windows.Markup.XamlReader]::Load($reader)}finally{$reader.Dispose()}
    $xr=[Xml.XmlReader]::Create((Join-Path $PSScriptRoot 'Details.xaml'))
    try{$detailsWindow=[Windows.Markup.XamlReader]::Load($xr)}finally{$xr.Dispose()}
    $detailsWindow.Add_Closing({param($sender,$event)if(-not $pc.closing){$event.Cancel=$true;$sender.Hide()}})
    $names=@('PageScroll','ModeBadge','Hero','Eyebrow','Headline','Explanation','ActionItems','Primary','DisconnectButton','ClientPickerPanel','DisconnectClients','HomeButton','ViewDetailsButton','UndoButton','CancelButton','Progress','CurrentStage','ProcessExpander','ProcessLog','DetailsExpander','DetailsText','CopyButton')
    foreach($name in $names){$pc.ui[$name]=$window.FindName($name);if(-not $pc.ui[$name]){$pc.ui[$name]=$detailsWindow.FindName($name)};if(-not $pc.ui[$name]){throw ('界面组件缺失：'+$name)}}
    $window.Width=[Math]::Min($window.Width,[Windows.SystemParameters]::WorkArea.Width-32)
    $window.Height=[Math]::Min($window.Height,[Windows.SystemParameters]::WorkArea.Height-40)
    $pc.ui.Primary.Add_Click({Invoke-PCPrimary})
    $pc.ui.HomeButton.Add_Click({$pc.disconnectRequested=$false;Start-PCWork Inspect})
    $pc.ui.DisconnectButton.Add_Click({Start-PCDisconnect})
    $pc.ui.ViewDetailsButton.Add_Click({$detailsWindow.Owner=$window;[void]$detailsWindow.ShowDialog()})
    $pc.ui.UndoButton.Add_Click({$pc.intent='Undo';Invoke-PCPrimary})
    $pc.ui.CancelButton.Add_Click({if($pc.job -and $pc.job.readOnly){$pc.job.control.cancel=$true;$pc.ui.CancelButton.IsEnabled=$false;Add-PCLog '正在取消，当前只读步骤结束后停止。'}})
    $pc.ui.CopyButton.Add_Click({try{[Windows.Clipboard]::SetText([string]$pc.copy);Add-PCLog '已复制诊断（已过滤凭据）。'}catch{Add-PCLog '剪贴板暂时被占用，请再点一次复制。'}})
    $timer=[Windows.Threading.DispatcherTimer]::new();$timer.Interval=[TimeSpan]::FromMilliseconds(120)
    $timer.Add_Tick({
        if(-not $pc.job){return}
        $pc.ticks++;$job=$pc.job;$event=$null
        while($job.queue.TryDequeue([ref]$event)){Add-PCLog $event.message;$event=$null}
        $pc.ui.CurrentStage.Text=$pc.lastMessage+'  ·  已用 '+[int]$job.watch.Elapsed.TotalSeconds+' 秒'
        if(-not $job.async.IsCompleted){return}
        try{
            $output=@($job.worker.EndInvoke($job.async))
            if(-not $output.Count){throw '工作线程没有返回结果。'}
            $result=$output[-1]
        }catch{$result=[pscustomobject]@{status='failed';message='执行没有返回完整结果，请重新检查。';error_type=$_.Exception.GetType().FullName}}
        finally{$job.worker.Dispose();$job.runspace.Dispose();$pc.job=$null;Set-PCBusy $false}
        $pc.renderFailure=$false
        try{Show-PCResult $result}
        catch{
            $pc.renderFailure=$true;$pc.pending=$null;$pc.copy=$null;$pc.ui.CopyButton.IsEnabled=$false
            Set-PCScreen '结果显示未完成，请重新检查' '没有根据不完整的显示继续执行操作。重新检查可以读取当前真实设置。' -Tone error
        }
        $pc.ui.PageScroll.ScrollToTop()
        if($SmokeTest){
            $pc.smokeResult=[pscustomobject]@{schema='proxyclean.ui-smoke.v1';status=if($result.status -eq 'inspected' -and $pc.ticks -gt 0 -and -not $pc.renderFailure){'pass'}else{'fail'};result=$result.status;dispatcher_ticks=$pc.ticks;progress_messages=$pc.ui.ProcessLog.Items.Count;shown=$true;mutations=$false;headline=$pc.ui.Headline.Text}
            $window.Close();return
        }
        if($pc.closing){$window.Close();return}
        if(-not $pc.initial){
            $pc.initial=$true
            if($result.status -eq 'inspected' -and -not $pc.renderFailure){Show-PCInitialAction $InitialAction}
        }
    })
    $window.Add_ContentRendered({if(-not $pc.initial -and -not $pc.job){Start-PCWork Inspect}})
    $window.Add_Closing({param($sender,$event)
        if($pc.job){
            $event.Cancel=$true
            if($pc.job.readOnly){$pc.closing=$true;$pc.job.control.cancel=$true;Add-PCLog '正在结束只读检查，随后关闭窗口。'}
            else{[void][Windows.MessageBox]::Show($window,'正在修改或恢复设置。为避免只完成一半，本次操作结束后才能关闭窗口。','操作尚未结束','OK','Information')}
        }
    })
    if($SelfTest){[pscustomobject]@{schema='proxyclean.ui-test.v2';status='constructed';controls=$names.Count;theme='white-green';shown=$false;automatic_mutations=$false}|ConvertTo-Json -Compress;return}
    $timer.Start();[void]$window.ShowDialog();$pc.closing=$true;$detailsWindow.Close()
    if($SmokeTest){if(-not $pc.smokeResult){throw 'GUI smoke test returned no result.'};$pc.smokeResult|ConvertTo-Json -Compress;if($pc.smokeResult.status -ne 'pass'){throw 'GUI smoke test failed.'}}
}catch{
    if($SelfTest -or $SmokeTest -or $AsJson){throw}
    $message='ProxyClean 未能打开。请保留完整文件夹，重新解压后双击“00-打开 ProxyClean”。需要 Windows PowerShell 5.1 或 PowerShell 7。'
    if($ExpectedSid -and $ExpectedSid -ne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value){$message='启动账户发生变化，未开始检查或修改。请使用原 Windows 账户授权后再打开，不要切换为另一位管理员。'}
    if('Windows.MessageBox' -as [type]){[void][Windows.MessageBox]::Show($message,'启动失败','OK','Error')}
    else{[void](New-Object -ComObject WScript.Shell).Popup($message,0,'启动失败',16)}
}finally{
    if(Get-Variable timer -ErrorAction SilentlyContinue){$timer.Stop()}
    if($pc.job -and $pc.job.async.IsCompleted){$pc.job.worker.Dispose();$pc.job.runspace.Dispose();$pc.job=$null}
}
