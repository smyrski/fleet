# typed: strict
# frozen_string_literal: true

require "yaml"
require "sorbet-runtime"
require "fleet/mcp/notion/markdown"

module Fleet
  module MCP
    module Notion
      # A write-up template: which database properties to set, which sections a page has,
      # and how model-supplied fields become Notion blocks. Templates are platform-owned
      # YAML under templates/notion/. Rendering is deterministic; the model never builds
      # blocks itself.
      class Template
        extend T::Sig

        class Field < T::Struct
          const :key, String
          const :description, String
          const :required, T::Boolean
        end

        class Section < T::Struct
          const :key, String
          const :heading, String
          const :required, T::Boolean
          const :format, String # text | bullets
          const :description, String
        end

        class Property < T::Struct
          const :name, String
          const :type, String                   # title | select | rich_text | url | date | status
          const :from, T.nilable(String)        # field key
          const :value, T.nilable(String)       # constant
          const :options, T::Array[String]
          const :platform, T::Boolean           # filled by the platform, not the model
        end

        class ValidationError < StandardError; end

        sig { returns(String) }
        attr_reader :name

        sig { returns(String) }
        attr_reader :description

        sig { returns(T::Array[Field]) }
        attr_reader :fields

        sig { returns(T::Array[Section]) }
        attr_reader :sections

        sig { returns(T::Array[Property]) }
        attr_reader :properties

        sig { params(path: String).returns(Template) }
        def self.load_file(path)
          new(YAML.safe_load_file(path, permitted_classes: [], aliases: false))
        end

        sig { params(dir: String).returns(T::Hash[String, Template]) }
        def self.load_dir(dir)
          Dir.glob(File.join(dir, "*.yaml")).to_h do |path|
            t = load_file(path)
            [t.name, t]
          end
        end

        sig { params(raw: T::Hash[String, T.untyped]).void }
        def initialize(raw)
          @name = T.let(raw.fetch("name"), String)
          @description = T.let(raw.fetch("description", ""), String)
          @title = T.let(raw.fetch("title", "{{title}}"), String)
          @fields = T.let(parse_fields(raw.fetch("fields", {})), T::Array[Field])
          @sections = T.let(parse_sections(raw.fetch("sections", [])), T::Array[Section])
          @properties = T.let(parse_properties(raw.fetch("properties", {})), T::Array[Property])
        end

        # JSON Schema for the create_writeup tool input: template fields + sections.
        sig { returns(T::Hash[String, T.untyped]) }
        def input_schema
          props = {}
          required = []
          fields.each do |f|
            props[f.key] = { "type" => "string", "description" => f.description }
            opts = properties.find { |p| p.from == f.key }&.options
            props[f.key]["enum"] = opts if opts && !opts.empty?
            required << f.key if f.required
          end
          sections.each do |s|
            props[s.key] = section_schema(s)
            required << s.key if s.required
          end
          { "type" => "object", "properties" => props, "required" => required, "additionalProperties" => false }
        end

        # Checks required fields/sections and enum options. Raises ValidationError naming the field.
        sig { params(input: T::Hash[String, T.untyped]).void }
        def validate!(input)
          fields.each { |f| validate_field!(f, input[f.key]) }
          sections.each do |s|
            raise ValidationError, "section '#{s.key}' is required" if s.required && blank?(input[s.key])
          end
          unknown = input.keys - fields.map(&:key) - sections.map(&:key)
          raise ValidationError, "unknown fields: #{unknown.join(', ')}" unless unknown.empty?
        end

        # Renders the page title, Notion property payload, and block children.
        sig do
          params(input: T::Hash[String, T.untyped], platform: T::Hash[String, String])
            .returns(T::Hash[String, T.untyped])
        end
        def render(input, platform: {})
          validate!(input)
          title = @title.gsub(/\{\{(\w+)\}\}/) { input[T.must(Regexp.last_match(1))].to_s }
          children = sections.flat_map { |s| section_blocks(s, input[s.key]) }
          children += provenance_blocks(platform) unless platform.empty?
          { "title" => title, "properties" => property_payloads(title, input, platform), "children" => children }
        end

        sig { params(section_key: String, content: T.untyped).returns(T::Array[T::Hash[String, T.untyped]]) }
        def section_blocks_for(section_key, content)
          section = sections.find { |s| s.key == section_key }
          raise ValidationError, "unknown section '#{section_key}'" unless section

          section_blocks(section, content)
        end

        private

        sig { params(field: Field, value: T.untyped).void }
        def validate_field!(field, value)
          raise ValidationError, "field '#{field.key}' is required" if field.required && blank?(value)

          opts = properties.find { |p| p.from == field.key }&.options
          return if opts.nil? || opts.empty? || blank?(value) || opts.include?(value.to_s)

          raise ValidationError, "field '#{field.key}' must be one of #{opts.join(', ')}"
        end

        sig do
          params(title: String, input: T::Hash[String, T.untyped], platform: T::Hash[String, String])
            .returns(T::Hash[String, T.untyped])
        end
        def property_payloads(title, input, platform)
          props = { "title" => { "title" => Markdown.rich_text(title) } }
          properties.each do |p|
            value = p.platform ? platform[T.must(p.from)] : (p.value || input[p.from.to_s])
            next if blank?(value)

            props[p.name] = property_payload(p.type, value.to_s)
          end
          props
        end

        sig { params(raw: T::Hash[String, T.untyped]).returns(T::Array[Field]) }
        def parse_fields(raw)
          raw.map do |key, v|
            Field.new(key: key.to_s, description: v.fetch("description", "").to_s,
                      required: v.fetch("required", false) == true)
          end
        end

        sig { params(raw: T::Array[T::Hash[String, T.untyped]]).returns(T::Array[Section]) }
        def parse_sections(raw)
          raw.map do |v|
            Section.new(key: v.fetch("key").to_s, heading: v.fetch("heading").to_s,
                        required: v.fetch("required", false) == true, format: v.fetch("format", "text").to_s,
                        description: v.fetch("description", "").to_s)
          end
        end

        sig { params(raw: T::Hash[String, T.untyped]).returns(T::Array[Property]) }
        def parse_properties(raw)
          raw.map do |name, v|
            Property.new(name: name.to_s, type: v.fetch("type").to_s, from: v["from"]&.to_s, value: v["value"]&.to_s,
                         options: Array(v["options"]).map(&:to_s), platform: v.fetch("platform", false) == true)
          end
        end

        sig { params(section: Section).returns(T::Hash[String, T.untyped]) }
        def section_schema(section)
          if section.format == "bullets"
            { "type" => "array", "items" => { "type" => "string" }, "description" => section.description }
          else
            { "type" => "string", "description" => section.description }
          end
        end

        sig { params(value: T.untyped).returns(T::Boolean) }
        def blank?(value)
          value.nil? || (value.respond_to?(:empty?) && value.empty?)
        end

        sig { params(type: String, value: String).returns(T::Hash[String, T.untyped]) }
        def property_payload(type, value)
          case type
          when "select" then { "select" => { "name" => value } }
          when "status" then { "status" => { "name" => value } }
          when "url" then { "url" => value }
          when "date" then { "date" => { "start" => value } }
          when "rich_text" then { "rich_text" => Markdown.rich_text(value) }
          else raise ValidationError, "unsupported property type '#{type}'"
          end
        end

        sig { params(section: Section, content: T.untyped).returns(T::Array[T::Hash[String, T.untyped]]) }
        def section_blocks(section, content)
          return [] if blank?(content)

          body = if section.format == "bullets"
                   Array(content).map { |item| Markdown.bullet(item.to_s) }
                 else
                   Markdown.blocks(content.to_s)
                 end
          [Markdown.heading(section.heading)] + body
        end

        sig { params(platform: T::Hash[String, String]).returns(T::Array[T::Hash[String, T.untyped]]) }
        def provenance_blocks(platform)
          lines = platform.map { |k, v| "#{k}: #{v}" }
          [Markdown.divider, Markdown.paragraph("Filed by Fleet. #{lines.join(' | ')}")]
        end
      end
    end
  end
end
