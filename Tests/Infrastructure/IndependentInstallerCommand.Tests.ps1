#Requires -Version 7.4
# SPDX-License-Identifier: MIT

Describe 'Independent installer command collision prompts' -Tag Unit {
  BeforeAll {
    $Toolkit = Join-Path $PSScriptRoot '../../Plugins/Installer.Toolkit'
    . (Join-Path $Toolkit 'Invoke-IndependentInstallerCommand.ps1')
    $Infrastructure = @(
      (Join-Path $Toolkit 'Libraries/ParserSupport/FileSystem.psm1')
      (Join-Path $Toolkit 'Libraries/Infrastructure/Binary.psm1')
    )
    $Libraries = Join-Path $TestDrive 'Libraries'
    $null = New-Item -ItemType Directory -Path (Join-Path $Libraries 'Installers') -Force
    @'
function Expand-PromptFixture {
  [CmdletBinding()]
  param([string]$Path, [string]$DestinationPath, [string]$CollisionAction)

  $Target = Resolve-InstallerExtractionTarget -DestinationPath $DestinationPath -RelativePath 'payload.txt' -CollisionAction $CollisionAction
  if ($Target.ShouldWrite) { [IO.File]::Copy($Path, $Target.Path, $Target.Disposition -eq 'Overwrite') }
  $Target
}
'@ | Set-Content -LiteralPath (Join-Path $Libraries 'Installers/PromptFixture.psm1')
    if (-not ('Dumplings.Tests.CollisionHost' -as [type])) {
      Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Collections.ObjectModel;
using System.Globalization;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Security;

namespace Dumplings.Tests {
    public sealed class CollisionHost : PSHost {
        public readonly CollisionUI Prompt = new();
        public override Guid InstanceId { get; } = Guid.NewGuid();
        public override string Name => "Collision test host";
        public override Version Version => new(1, 0);
        public override PSHostUserInterface UI => Prompt;
        public override CultureInfo CurrentCulture => CultureInfo.InvariantCulture;
        public override CultureInfo CurrentUICulture => CultureInfo.InvariantCulture;
        public override void EnterNestedPrompt() => throw new NotSupportedException();
        public override void ExitNestedPrompt() => throw new NotSupportedException();
        public override void NotifyBeginApplication() {}
        public override void NotifyEndApplication() {}
        public override void SetShouldExit(int exitCode) => throw new NotSupportedException();
    }

    public sealed class CollisionUI : PSHostUserInterface {
        public int Calls { get; private set; }
        public int Choice { get; set; } = 1;
        public bool Unavailable { get; set; }
        public string LastMessage { get; private set; }
        public override int PromptForChoice(string caption, string message, Collection<ChoiceDescription> choices, int defaultChoice) {
            Calls++;
            LastMessage = message;
            return Unavailable ? throw new NotSupportedException() : Choice;
        }
        public override PSHostRawUserInterface RawUI => null;
        public override string ReadLine() => throw new NotSupportedException();
        public override SecureString ReadLineAsSecureString() => throw new NotSupportedException();
        public override Dictionary<string, PSObject> Prompt(string caption, string message, Collection<FieldDescription> descriptions) => throw new NotSupportedException();
        public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName) => throw new NotSupportedException();
        public override PSCredential PromptForCredential(string caption, string message, string userName, string targetName, PSCredentialTypes allowed, PSCredentialUIOptions options) => throw new NotSupportedException();
        public override void Write(string value) {}
        public override void Write(ConsoleColor foreground, ConsoleColor background, string value) {}
        public override void WriteLine(string value) {}
        public override void WriteErrorLine(string value) {}
        public override void WriteDebugLine(string value) {}
        public override void WriteProgress(long sourceId, ProgressRecord record) {}
        public override void WriteVerboseLine(string value) {}
        public override void WriteWarningLine(string value) {}
    }
}
'@
    }
    $Source = Join-Path $TestDrive 'source.txt'
    [IO.File]::WriteAllText($Source, 'new payload')
    $Invocation = @{ LibraryRoot = $Libraries; ModuleName = 'PromptFixture'; Command = 'Expand-PromptFixture'; Path = $Source; ImportPath = $Infrastructure }
  }

  BeforeEach {
    $Destination = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Payload = Join-Path $Destination 'payload.txt'
    $Options = @{ DestinationPath = $Destination; CollisionAction = 'Prompt' }
    $CallerHost = [Dumplings.Tests.CollisionHost]::new()
  }

  It 'rejects Prompt without an explicit caller host' {
    { Invoke-IndependentInstallerCommand @Invocation -Options $Options } | Should -Throw '*noninteractive*Prompt*'
    Test-Path -LiteralPath $Payload | Should -BeFalse
  }

  It 'keeps the independent expansion default noninteractive' {
    [IO.File]::WriteAllText($Payload, 'existing payload')
    $Result = Invoke-IndependentInstallerCommand @Invocation -Options @{ DestinationPath = $Destination }
    $Result.Disposition | Should -BeExactly 'Rename'
    [IO.File]::ReadAllText($Payload) | Should -BeExactly 'existing payload'
    [IO.File]::ReadAllText($Result.Path) | Should -BeExactly 'new payload'
  }

  It 'writes a new output without asking the caller host' {
    $CallerHost.Prompt.Unavailable = $true
    (Invoke-IndependentInstallerCommand @Invocation -Options $Options -PromptHost $CallerHost).Disposition | Should -BeExactly 'Create'
    [IO.File]::ReadAllText($Payload) | Should -BeExactly 'new payload'
    $CallerHost.Prompt.Calls | Should -Be 0
  }

  It 'applies the caller host choice <Disposition> on a collision' -ForEach @(
    @{ Choice = 1; Disposition = 'Skip'; Expected = 'existing payload' }
    @{ Choice = 2; Disposition = 'Overwrite'; Expected = 'new payload' }
  ) {
    [IO.File]::WriteAllText($Payload, 'existing payload')
    $CallerHost.Prompt.Choice = $Choice
    (Invoke-IndependentInstallerCommand @Invocation -Options $Options -PromptHost $CallerHost).Disposition | Should -BeExactly $Disposition
    [IO.File]::ReadAllText($Payload) | Should -BeExactly $Expected
    $CallerHost.Prompt.Calls | Should -Be 1
    $CallerHost.Prompt.LastMessage | Should -BeLike "*$Payload"
    @(Get-ChildItem -LiteralPath $Destination -File).Count | Should -Be 1
  }

  It 'reports an unavailable prompt without overwriting or renaming the existing output' {
    [IO.File]::WriteAllText($Payload, 'existing payload')
    $CallerHost.Prompt.Unavailable = $true
    { Invoke-IndependentInstallerCommand @Invocation -Options $Options -PromptHost $CallerHost } | Should -Throw '*host cannot prompt*Specify -CollisionAction explicitly*'
    $CallerHost.Prompt.Calls | Should -Be 1
    [IO.File]::ReadAllText($Payload) | Should -BeExactly 'existing payload'
    @(Get-ChildItem -LiteralPath $Destination -File).Count | Should -Be 1
  }
}
