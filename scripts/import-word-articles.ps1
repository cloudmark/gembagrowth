param(
  [string]$SourceDirectory = (Join-Path $PSScriptRoot '..\_incoming'),
  [string]$PostsDirectory = (Join-Path $PSScriptRoot '..\_posts'),
  [datetime]$FirstPublishDate = [datetime]::new(2026, 11, 23)
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem

$script:WordNamespace = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
$script:RelationshipNamespace = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
$script:Namespaces = $null
$script:Relationships = @{}

function Get-XmlValue($Node, [string]$Name) {
  if ($null -eq $Node) { return '' }
  return $Node.GetAttribute($Name, $script:WordNamespace)
}

function Test-FormattingEnabled($Node) {
  if ($null -eq $Node) { return $false }
  $value = Get-XmlValue $Node 'val'
  return $value -notin @('0', 'false', 'off')
}

function Get-PlainText($Node) {
  return (($Node.SelectNodes('.//w:t', $script:Namespaces) | ForEach-Object { $_.InnerText }) -join '')
}

function Convert-Run($Run) {
  $text = ''
  foreach ($child in $Run.ChildNodes) {
    switch ($child.LocalName) {
      't' { $text += $child.InnerText }
      'tab' { $text += "`t" }
      'br' { $text += "`n" }
      'cr' { $text += "`n" }
      'noBreakHyphen' { $text += '-' }
      'softHyphen' { $text += '-' }
    }
  }

  $properties = $Run.SelectSingleNode('./w:rPr', $script:Namespaces)
  $boldNode = if ($properties) { $properties.SelectSingleNode('./w:b', $script:Namespaces) } else { $null }
  $italicNode = if ($properties) { $properties.SelectSingleNode('./w:i', $script:Namespaces) } else { $null }
  $bold = Test-FormattingEnabled $boldNode
  $italic = Test-FormattingEnabled $italicNode
  if ($bold -and $italic) { return "***$text***" }
  if ($bold) { return "**$text**" }
  if ($italic) { return "*$text*" }
  return $text
}

function Convert-Inline($Node) {
  $text = ''
  foreach ($child in $Node.ChildNodes) {
    if ($child.LocalName -eq 'pPr') { continue }
    if ($child.LocalName -eq 'r') {
      $text += Convert-Run $child
    } elseif ($child.LocalName -eq 'hyperlink') {
      $linkText = Convert-Inline $child
      $relationshipId = $child.GetAttribute('id', $script:RelationshipNamespace)
      $target = $script:Relationships[$relationshipId]
      if ($target) { $text += "[$linkText]($target)" } else { $text += $linkText }
    } elseif ($child.HasChildNodes) {
      $text += Convert-Inline $child
    }
  }
  return $text
}

function Get-HeadingLevel([string]$StyleName) {
  if ($StyleName -match '^Heading([1-9])$') { return [int]$Matches[1] }
  if ($StyleName -eq 'Heading') { return 1 }
  return 0
}

function ConvertTo-YamlString([string]$Value) {
  return "'" + $Value.Replace("'", "''") + "'"
}

function ConvertTo-Slug([string]$Value) {
  $normalized = $Value.Normalize([Text.NormalizationForm]::FormD)
  $normalized = [regex]::Replace($normalized, '\p{Mn}', '')
  $slug = [regex]::Replace($normalized.ToLowerInvariant(), '[^a-z0-9]+', '-').Trim('-')
  return $slug
}

function Get-DocumentData($File) {
  $archive = [System.IO.Compression.ZipFile]::OpenRead($File.FullName)
  try {
    $documentEntry = $archive.GetEntry('word/document.xml')
    if ($null -eq $documentEntry) { throw "Missing document.xml in $($File.Name)" }
    $reader = [System.IO.StreamReader]::new($documentEntry.Open())
    try { [xml]$document = $reader.ReadToEnd() } finally { $reader.Dispose() }

    $script:Namespaces = [System.Xml.XmlNamespaceManager]::new($document.NameTable)
    $script:Namespaces.AddNamespace('w', $script:WordNamespace)
    $script:Namespaces.AddNamespace('r', $script:RelationshipNamespace)
    $script:Relationships = @{}

    $relationshipsEntry = $archive.GetEntry('word/_rels/document.xml.rels')
    if ($relationshipsEntry) {
      $relationshipReader = [System.IO.StreamReader]::new($relationshipsEntry.Open())
      try { [xml]$relationshipDocument = $relationshipReader.ReadToEnd() } finally { $relationshipReader.Dispose() }
      $relationshipNamespaces = [System.Xml.XmlNamespaceManager]::new($relationshipDocument.NameTable)
      $relationshipNamespaces.AddNamespace('rel', 'http://schemas.openxmlformats.org/package/2006/relationships')
      foreach ($relationship in $relationshipDocument.SelectNodes('//rel:Relationship', $relationshipNamespaces)) {
        if ($relationship.GetAttribute('TargetMode') -eq 'External') {
          $script:Relationships[$relationship.GetAttribute('Id')] = $relationship.GetAttribute('Target')
        }
      }
    }

    $numberFormats = @{}
    $numberingEntry = $archive.GetEntry('word/numbering.xml')
    if ($numberingEntry) {
      $numberingReader = [System.IO.StreamReader]::new($numberingEntry.Open())
      try { [xml]$numberingDocument = $numberingReader.ReadToEnd() } finally { $numberingReader.Dispose() }
      $numberingNamespaces = [System.Xml.XmlNamespaceManager]::new($numberingDocument.NameTable)
      $numberingNamespaces.AddNamespace('w', $script:WordNamespace)
      $abstractFormats = @{}
      foreach ($abstractNumber in $numberingDocument.SelectNodes('//w:abstractNum', $numberingNamespaces)) {
        $abstractId = Get-XmlValue $abstractNumber 'abstractNumId'
        foreach ($level in $abstractNumber.SelectNodes('./w:lvl', $numberingNamespaces)) {
          $levelNumber = Get-XmlValue $level 'ilvl'
          $formatNode = $level.SelectSingleNode('./w:numFmt', $numberingNamespaces)
          $abstractFormats["$abstractId|$levelNumber"] = if ($formatNode) { Get-XmlValue $formatNode 'val' } else { 'bullet' }
        }
      }
      foreach ($number in $numberingDocument.SelectNodes('//w:num', $numberingNamespaces)) {
        $numberId = Get-XmlValue $number 'numId'
        $abstractId = Get-XmlValue ($number.SelectSingleNode('./w:abstractNumId', $numberingNamespaces)) 'val'
        foreach ($key in $abstractFormats.Keys) {
          if ($key -like "$abstractId|*") {
            $levelNumber = $key.Split('|')[1]
            $numberFormats["$numberId|$levelNumber"] = $abstractFormats[$key]
          }
        }
      }
    }

    $paragraphs = @()
    foreach ($paragraph in $document.SelectNodes('//w:body/w:p', $script:Namespaces)) {
      $text = (Convert-Inline $paragraph).Trim()
      if (-not $text) { continue }
      $styleNode = $paragraph.SelectSingleNode('./w:pPr/w:pStyle', $script:Namespaces)
      $styleName = if ($styleNode) { Get-XmlValue $styleNode 'val' } else { 'Normal' }
      $numberNode = $paragraph.SelectSingleNode('./w:pPr/w:numPr', $script:Namespaces)
      $listFormat = ''
      $listLevel = 0
      if ($numberNode) {
        $numberId = Get-XmlValue ($numberNode.SelectSingleNode('./w:numId', $script:Namespaces)) 'val'
        $levelValue = Get-XmlValue ($numberNode.SelectSingleNode('./w:ilvl', $script:Namespaces)) 'val'
        if ($levelValue) { $listLevel = [int]$levelValue }
        $listFormat = $numberFormats["$numberId|$levelValue"]
      }
      $runs = $paragraph.SelectNodes('.//w:r', $script:Namespaces)
      $allRunsBold = $runs.Count -gt 0
      foreach ($run in $runs) {
        $properties = $run.SelectSingleNode('./w:rPr', $script:Namespaces)
        $boldNode = if ($properties) { $properties.SelectSingleNode('./w:b', $script:Namespaces) } else { $null }
        if (-not (Test-FormattingEnabled $boldNode)) { $allRunsBold = $false; break }
      }
      $paragraphs += [pscustomobject]@{
        Node = $paragraph
        Text = $text
        PlainText = (Get-PlainText $paragraph).Trim()
        Style = $styleName
        Heading = (Get-HeadingLevel $styleName)
        ListFormat = $listFormat
        ListLevel = $listLevel
        AllRunsBold = $allRunsBold
      }
    }

    return $paragraphs
  } finally {
    $archive.Dispose()
  }
}

$files = @(Get-ChildItem -LiteralPath $SourceDirectory -Filter '*.docx' -File | Sort-Object @{ Expression = { [int]([regex]::Match($_.BaseName, '^\d+').Value) } }, Name)
if ($files.Count -eq 0) { throw "No DOCX files found in $SourceDirectory" }

$plans = @()
foreach ($file in $files) {
  $paragraphs = @(Get-DocumentData $file)
  if ($paragraphs.Count -eq 0) { throw "No readable paragraphs found in $($file.Name)" }

  $first = $paragraphs[0]
  $titleIsInBody = $false
  if ($first.Heading -gt 0 -or ($first.AllRunsBold -and $first.PlainText.Length -lt 180)) {
    $title = $first.PlainText
    $titleIsInBody = $true
    $titleLevel = if ($first.Heading -gt 0) { $first.Heading } else { 1 }
  } else {
    $title = [regex]::Replace($file.BaseName, '^\d+\s*-\s*', '').Replace('_', ' ').Trim()
    $titleLevel = 1
  }

  $number = [regex]::Match($file.BaseName, '^\d+').Value
  if (-not $number) { throw "Article filename has no leading number: $($file.Name)" }
  $slug = "$number-$(ConvertTo-Slug $title)"
  $outputName = "DRAFT-$slug.md"
  $outputPath = Join-Path $PostsDirectory $outputName
  if (Test-Path -LiteralPath $outputPath) { throw "Refusing to overwrite existing post: $outputName" }

  $markdownLines = [System.Collections.Generic.List[string]]::new()
  $previousWasList = $false
  $excerpt = ''
  foreach ($paragraph in $paragraphs) {
    if ($titleIsInBody -and [object]::ReferenceEquals($paragraph.Node, $first.Node)) { continue }
    if (-not $excerpt -and -not $paragraph.ListFormat -and $paragraph.Heading -eq 0) {
      $excerpt = $paragraph.PlainText
      if ($excerpt.Length -gt 220) { $excerpt = $excerpt.Substring(0, 217).TrimEnd() + '...' }
    }

    $content = Convert-Inline $paragraph.Node
    $line = $content.Trim()
    if (-not $line) { continue }
    if ($paragraph.Heading -gt 0) {
      $markdownLevel = [math]::Max(2, $paragraph.Heading + 2 - $titleLevel)
      $line = ('#' * $markdownLevel) + ' ' + $line
    } elseif ($paragraph.ListFormat) {
      $indent = '  ' * $paragraph.ListLevel
      $marker = if ($paragraph.ListFormat -in @('decimal', 'lowerLetter', 'upperLetter', 'lowerRoman', 'upperRoman')) { '1. ' } else { '- ' }
      $line = $indent + $marker + $line
    }

    $isList = [bool]$paragraph.ListFormat
    if ($markdownLines.Count -gt 0 -and $markdownLines[$markdownLines.Count - 1] -ne '' -and -not ($isList -and $previousWasList)) {
      $markdownLines.Add('')
    }
    $markdownLines.Add($line)
    $previousWasList = $isList
  }

  $body = ($markdownLines -join "`n").Trim()
  if (-not $body) { throw "Generated article body is empty for $($file.Name)" }
  if (-not $excerpt) { $excerpt = $title }

  $plans += [pscustomobject]@{
    Source = $file.Name
    OutputPath = $outputPath
    OutputName = $outputName
    Title = $title
    Slug = $slug
    Excerpt = $excerpt
    Body = $body
  }
}

$duplicateOutputs = $plans | Group-Object OutputName | Where-Object Count -gt 1
if ($duplicateOutputs) { throw "Multiple source files generate the same draft filename: $($duplicateOutputs.Name -join ', ')" }

for ($index = 0; $index -lt $plans.Count; $index++) {
  $plan = $plans[$index]
  $date = $FirstPublishDate.Date.AddDays(14 * $index).ToString('yyyy-MM-dd')
  $frontmatter = @(
    '---'
    "title: $(ConvertTo-YamlString $plan.Title)"
    "slug: $(ConvertTo-YamlString $plan.Slug)"
    "date: '$date'"
    "excerpt: $(ConvertTo-YamlString $plan.Excerpt)"
    "coverImage: ''"
    "author: 'Matthew Galea'"
    'tags: []'
    'published: false'
    '---'
    ''
    $plan.Body
    ''
  ) -join "`n"
  [System.IO.File]::WriteAllText($plan.OutputPath, $frontmatter, [System.Text.UTF8Encoding]::new($false))
  Write-Output "$date  $($plan.OutputName)  <=  $($plan.Source)"
}