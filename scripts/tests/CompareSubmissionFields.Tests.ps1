# Pester 5 tests for Compare-SubmissionFields diff-path walking, bounds and
# segment filtering (Add-JsonDiffPath, Add-DiffPath, Get-ListedPathSegment).
# Run: Invoke-Pester -Path scripts/tests -Output Detailed

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..' 'MsStoreRunner.psm1') -Force
  Import-Module (Join-Path $PSScriptRoot 'FakeStoreApi.psm1') -Force
  $script:SubId = '1234567895000000004'
  $script:Injected = '::error::|::warning::|::set-output|::add-mask|pwned'

  $s = New-FakeStore
  $s.Sub = @{ id = $SubId; status = 'PendingCommit'; applicationPackages = @(@{ fileName = 'a.msixupload'; fileStatus = 'Uploaded' }) }
  $script:Before = Get-FakeSubmission $s
  $script:Kept = Get-SubmissionComparedFields -SubmissionJson $Before

  function script:Edit-Submission([scriptblock]$Change) {
    $o = [System.Text.Json.Nodes.JsonNodeOptions]::new(); $o.PropertyNameCaseInsensitive = $true
    $n = [System.Text.Json.Nodes.JsonNode]::Parse($Before, $o)
    & $Change $n
    $n.ToJsonString()
  }

  function script:Reset-StoreSecrets {
    & (Get-Module MsStoreRunner) {
      $script:KnownSecrets.Clear(); $script:SecretPattern = $null
      if (Get-Variable -Name SecretInputs -Scope Script -ErrorAction Ignore) { $script:SecretInputs.Clear() }
    }
  }
}

Describe 'Compare-SubmissionFields (diff-path traversal, bounds and allowlist)' {
  AfterAll { Reset-StoreSecrets }

  It 'reports indexed paths for same-length lists and the list path when the length changes (<Case>)' -ForEach @(
    @{ Case = 'a keyword changed in a same-length list'; Path = 'listings.en-us.baseListing.keywords[0]'
       Change = { param($n) $n['listings']['en-us']['baseListing']['keywords'][0] = [System.Text.Json.Nodes.JsonValue]::Create('PlantedKeyword') } }
    @{ Case = 'an image description changed in a same-length object list'; Path = 'listings.en-us.baseListing.images[0].description'
       Change = { param($n) $n['listings']['en-us']['baseListing']['images'][0]['description'] = [System.Text.Json.Nodes.JsonValue]::Create('PlantedDesc') } }
    @{ Case = 'a keyword was added to a list'; Path = 'listings.en-us.baseListing.keywords'
       Change = { param($n) $n['listings']['en-us']['baseListing']['keywords'].Add([System.Text.Json.Nodes.JsonValue]::Create('PlantedExtra')) } }
    @{ Case = 'a feature was removed from a list'; Path = 'listings.en-us.baseListing.features'
       Change = { param($n) $n['listings']['en-us']['baseListing']['features'].RemoveAt(0) } }
  ) {
    $d = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson (Edit-Submission $Change)
    @($d.Changed) | Should -Be @('listings')
    @($d.Paths) | Should -Be @($Path)
    ($d.Paths -join ' ') | Should -Not -Match 'Planted'
  }

  It 'reports only the [1] path when index 0 is unchanged and only index 1 differs (<Case>)' -ForEach @(
    @{ Case = 'a scalar list (keywords)'; Path = 'listings.en-us.baseListing.keywords[1]'
       Setup = { param($n) $n['listings']['en-us']['baseListing']['keywords'] = [System.Text.Json.Nodes.JsonNode]::Parse('["keep","beforeVal"]') }
       Change = { param($n) $n['listings']['en-us']['baseListing']['keywords'][1] = [System.Text.Json.Nodes.JsonValue]::Create('PlantedSecond') } }
    @{ Case = 'an object list (images)'; Path = 'listings.en-us.baseListing.images[1].description'
       Setup = { param($n) $n['listings']['en-us']['baseListing']['images'] = [System.Text.Json.Nodes.JsonNode]::Parse('[{"description":"keep"},{"description":"beforeVal"}]') }
       Change = { param($n) $n['listings']['en-us']['baseListing']['images'][1]['description'] = [System.Text.Json.Nodes.JsonValue]::Create('PlantedSecond') } }
  ) {
    $setup = $Setup; $change = $Change
    $want = Get-SubmissionComparedFields -SubmissionJson (Edit-Submission $setup)
    $got = Edit-Submission { param($n) & $setup $n; & $change $n }.GetNewClosure()
    $d = Compare-SubmissionFields -ExpectedJson $want -SubmissionJson $got
    @($d.Changed) | Should -Be @('listings')
    @($d.Paths) | Should -BeExactly @($Path)
    ($d.Paths -join ' ') | Should -Not -Match 'keep|beforeVal|PlantedSecond'
  }

  It 'stops descending at MaxDiffDepth (6) when a nested object differs deeper than six segments' {
    $want = Get-SubmissionComparedFields -SubmissionJson (Edit-Submission {
      param($n) $n['listings']['en-us']['baseListing']['images'][0]['description'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"title":"beforeVal"}')
    })
    $got = Edit-Submission {
      param($n) $n['listings']['en-us']['baseListing']['images'][0]['description'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"title":"afterVal"}')
    }
    $d = Compare-SubmissionFields -ExpectedJson $want -SubmissionJson $got
    @($d.Changed) | Should -Be @('listings')
    @($d.Paths) | Should -Be @('listings.en-us.baseListing.images[0].description')
    ($d.Paths -join ' ') | Should -Not -Match 'title|beforeVal|afterVal'
  }

  It 'stops at [unlisted field name] and does not descend into nested keys underneath it' {
    $want = Get-SubmissionComparedFields -SubmissionJson (Edit-Submission {
      param($n) $n['listings']['en-us']['baseListing']['customExtra'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"title":"beforeVal"}')
    })
    $got = Edit-Submission {
      param($n) $n['listings']['en-us']['baseListing']['customExtra'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"title":"afterVal"}')
    }
    $d = Compare-SubmissionFields -ExpectedJson $want -SubmissionJson $got
    @($d.Changed) | Should -Be @('listings')
    @($d.Paths) | Should -Be @('listings.en-us.baseListing.[unlisted field name]')
    ($d.Paths -join ' ') | Should -Not -Match 'customExtra|title|beforeVal|afterVal'
  }

  It 'keeps all 40 diff paths at MaxDiffPaths and caps past 40 with one [more paths not shown] (<Source>)' -ForEach @(
    @{ Source = 'pricing markets'; Field = 'pricing'; Prefix = 'pricing.marketSpecificPricings.' }
    @{ Source = 'listings'; Field = 'listings'; Prefix = 'listings.' }
  ) {
    $codes = @(foreach ($a in 'A', 'B') { foreach ($b in [char]'A'..[char]'Z') { "$a$b" } })[0..44]
    $src = $Source
    $build = {
      param([int]$Count)
      Edit-Submission {
        param($n)
        for ($i = 0; $i -lt $Count; $i++) {
          if ($src -ceq 'pricing markets') { $n['pricing']['marketSpecificPricings'][$codes[$i]] = [System.Text.Json.Nodes.JsonValue]::Create('Tier2') }
          else { $n['listings']["$($codes[$i].ToLowerInvariant())-aa"] = [System.Text.Json.Nodes.JsonObject]::new() }
        }
      }
    }

    $wantFirst40 = @(for ($i = 0; $i -lt 40; $i++) {
      if ($src -ceq 'pricing markets') { "$Prefix$($codes[$i])" }
      else { "$Prefix$($codes[$i].ToLowerInvariant())-aa" }
    })

    $at40 = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson (& $build 40)
    @($at40.Changed) | Should -Be @($Field)
    $at40.Paths.Count | Should -Be 40
    for ($i = 0; $i -lt 40; $i++) { $at40.Paths[$i] | Should -BeExactly $wantFirst40[$i] }

    $over = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson (& $build 45)
    @($over.Changed) | Should -Be @($Field)
    $over.Paths.Count | Should -Be 41
    for ($i = 0; $i -lt 40; $i++) { $over.Paths[$i] | Should -BeExactly $wantFirst40[$i] }
    $over.Paths[40] | Should -BeExactly '[more paths not shown]'
  }

  It 'deduplicates repeated mapped paths when multiple unlisted keys map to the same path' {
    $after = Edit-Submission {
      param($n)
      $n['pricing']['marketSpecificPricings']['NotAMarket1'] = [System.Text.Json.Nodes.JsonValue]::Create('Tier1')
      $n['pricing']['marketSpecificPricings']['NotAMarket2'] = [System.Text.Json.Nodes.JsonValue]::Create('Tier2')
      $n['listings']['en-us']['baseListing']['extraOne'] = [System.Text.Json.Nodes.JsonValue]::Create('a')
      $n['listings']['en-us']['baseListing']['extraTwo'] = [System.Text.Json.Nodes.JsonValue]::Create('b')
    }
    $d = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson $after
    @($d.Changed | Sort-Object) | Should -Be @('listings', 'pricing')
    @($d.Paths | Sort-Object) | Should -Be @('listings.en-us.baseListing.[unlisted field name]', 'pricing.marketSpecificPricings.[unlisted field name]')
  }

  It 'replaces invalid market codes under pricing.marketSpecificPricings with [unlisted field name] (<Case>)' -ForEach @(
    @{ Case = 'three letters'; Key = 'USA' }
    @{ Case = 'a digit'; Key = 'H1' }
    @{ Case = 'workflow command text'; Key = 'HK::error::pwned' }
  ) {
    $k = $Key
    $after = Edit-Submission { param($n) $n['pricing']['marketSpecificPricings'][$k] = [System.Text.Json.Nodes.JsonValue]::Create('Tier2') }.GetNewClosure()
    $d = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson $after
    @($d.Changed) | Should -Be @('pricing')
    @($d.Paths) | Should -Be @('pricing.marketSpecificPricings.[unlisted field name]')
    ($d.Paths -join ' ') | Should -Not -Match "$([regex]::Escape($Key))|$Injected"
  }

  It 'keeps valid listing language tags and replaces invalid ones with [unlisted field name] (<Case>)' -ForEach @(
    @{ Case = 'a three-part language tag'; Key = 'zh-Hans-HK'; Want = 'listings.zh-Hans-HK' }
    @{ Case = 'an underscore'; Key = 'en_US'; Want = 'listings.[unlisted field name]' }
    @{ Case = 'spaces'; Key = 'not a locale'; Want = 'listings.[unlisted field name]' }
    @{ Case = 'workflow command text'; Key = 'en-us::error::pwned'; Want = 'listings.[unlisted field name]' }
  ) {
    $k = $Key
    $after = Edit-Submission { param($n) $n['listings'][$k] = [System.Text.Json.Nodes.JsonObject]::new() }.GetNewClosure()
    $d = Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson $after
    @($d.Changed) | Should -Be @('listings')
    @($d.Paths) | Should -Be @($Want)
    ($d.Paths -join ' ') | Should -Not -Match $Injected
  }

  It 'replaces a listing language tag that holds a registered secret with [unlisted field name]' {
    $added = Edit-Submission { param($n) $n['listings']['xx-yy'] = [System.Text.Json.Nodes.JsonObject]::new() }
    $wantWith = Get-SubmissionComparedFields -SubmissionJson (Edit-Submission {
      param($n) $n['listings']['xx-yy'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"baseListing":{"title":"beforeVal"}}')
    })
    $gotWith = Edit-Submission {
      param($n) $n['listings']['xx-yy'] = [System.Text.Json.Nodes.JsonNode]::Parse('{"baseListing":{"title":"afterVal"}}')
    }
    Reset-StoreSecrets
    try {
      @((Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson $added).Paths) | Should -Be @('listings.xx-yy')
      @((Compare-SubmissionFields -ExpectedJson $wantWith -SubmissionJson $gotWith).Paths) | Should -Be @('listings.xx-yy.baseListing.title')
      & (Get-Module MsStoreRunner) { Register-StoreSecret 'xx-yy' }
      foreach ($d in (Compare-SubmissionFields -ExpectedJson $Kept -SubmissionJson $added),
                     (Compare-SubmissionFields -ExpectedJson $wantWith -SubmissionJson $gotWith)) {
        @($d.Changed) | Should -Be @('listings')
        @($d.Paths) | Should -Be @('listings.[unlisted field name]')
        ($d.Paths -join ' ') | Should -Not -Match 'xx-yy|title|beforeVal|afterVal'
      }
    } finally { Reset-StoreSecrets }
  }
}
