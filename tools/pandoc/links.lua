-- Rewrite links between chapters for a single-document (PDF) build.
--   03-domains.md#some-anchor  ->  #some-anchor
--   03-domains.md              ->  #<identifier of that chapter's title>
-- Chapter titles are collected in a first pass over the document.

local chapter_ids = {}

local function collect(doc)
  -- Each chapter file starts with a level-1 header. Pandoc concatenates the
  -- inputs in order, so we map files to headers by order, using the input
  -- file list from PANDOC_STATE.
  local files = PANDOC_STATE.input_files
  local i = 0
  for _, blk in ipairs(doc.blocks) do
    if blk.t == "Header" and blk.level == 1 then
      i = i + 1
      if files[i] then
        chapter_ids[files[i]] = blk.identifier
      end
    end
  end
  return nil
end

local function relink(link)
  local target = link.target
  if target:match("^%a[%w+.-]*:") then return nil end -- external URL
  local file, anchor = target:match("^([%w%-_]+%.md)#(.+)$")
  if file then
    link.target = "#" .. anchor
    return link
  end
  file = target:match("^([%w%-_]+%.md)$")
  if file and chapter_ids[file] then
    link.target = "#" .. chapter_ids[file]
    return link
  end
  return nil
end

function Pandoc(doc)
  collect(doc)
  return doc:walk({ Link = relink })
end
