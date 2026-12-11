#!/usr/bin/env ruby
# Rebuilds the language data behind the Languages bar from GitHub Linguist
# (MIT), so SourceDeck counts files the way GitHub does.
#   ./scripts/update-linguist.rb           # the tag below
#   ./scripts/update-linguist.rb v9.9.0
#
# Keeps only what the counting needs, and turns Ruby regexes into ICU ones:
# Ruby's (?m) is ICU's (?s); Ruby's ^ and $ always match at line breaks, so
# the app compiles every pattern with .anchorsMatchLines.
# Uses the Ruby that ships with macOS (2.6): no gems.
require 'yaml'
require 'json'
require 'open-uri'

TAG = ARGV[0] || 'v9.8.2'
BASE = "https://raw.githubusercontent.com/github-linguist/linguist/#{TAG}"
OUT = File.expand_path('../SourceDeckCore/Sources/SourceDeckCore/Resources', __dir__)

def fetch(path)
  URI.open("#{BASE}/#{path}", &:read)
end

def yaml(path)
  YAML.safe_load(fetch(path))
end

# (?im) → (?is), (?m: → (?s:, (?-m) → (?-s)
def icu(pattern)
  pattern.gsub(/\(\?([a-z]*)(-[a-z]*)?([:)])/) do
    on = Regexp.last_match(1).tr('m', 's')
    off = Regexp.last_match(2).to_s.tr('m', 's')
    "(?#{on}#{off}#{Regexp.last_match(3)}"
  end
end

# A list of patterns matches when any does, each keeping its own flags.
def union(value)
  patterns = Array(value).map { |pattern| icu(pattern) }
  patterns.size == 1 ? patterns[0] : patterns.map { |pattern| "(?:#{pattern})" }.join('|')
end

def rule(named, value)
  if value['and']
    { 'and' => value['and'].map { |part| rule(named, part) } }
  elsif value['pattern']
    { 'pattern' => union(value['pattern']) }
  elsif value['negative_pattern']
    { 'negative' => union(value['negative_pattern']) }
  elsif value['named_pattern']
    { 'pattern' => named.fetch(value['named_pattern']) }
  else
    {}
  end
end

languages = yaml('lib/linguist/languages.yml').map do |name, info|
  {
    'name' => name,
    'type' => info['type'],
    'color' => info['color'],
    'group' => info['group'],
    'aliases' => [name.downcase.gsub(/\s/, '-')] | Array(info['aliases']).map(&:downcase),
    'extensions' => Array(info['extensions']).map(&:downcase),
    'filenames' => Array(info['filenames']),
    'interpreters' => Array(info['interpreters']),
  }.reject { |_, value| value.nil? || value == [] }
end

heuristics = yaml('lib/linguist/heuristics.yml')
named = heuristics['named_patterns'].map { |key, value| [key, union(value)] }.to_h
disambiguations = heuristics['disambiguations'].map do |entry|
  {
    'extensions' => entry['extensions'],
    'rules' => entry['rules'].map do |value|
      rule(named, value).merge('languages' => Array(value['language']))
    end,
  }
end

data = {
  'source' => "github-linguist/linguist #{TAG}",
  'languages' => languages,
  'generic' => yaml('lib/linguist/generic.yml')['extensions'],
  'vendor' => yaml('lib/linguist/vendor.yml').map { |pattern| icu(pattern) },
  'documentation' => yaml('lib/linguist/documentation.yml').map { |pattern| icu(pattern) },
  'heuristics' => disambiguations,
}

File.write(File.join(OUT, 'linguist.json'), JSON.generate(data) + "\n")
File.write(File.join(OUT, 'linguist-LICENSE.txt'), fetch('LICENSE'))
puts "#{languages.size} languages, #{disambiguations.size} heuristics from #{TAG}"
