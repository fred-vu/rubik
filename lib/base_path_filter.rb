# frozen_string_literal: true

class BasePathFilter < Nanoc::Filter
  identifier :base_path

  def run(content, params = {})
    configured = (params[:configured] || "/rubik").sub(%r{/\z}, "")
    active = params.fetch(:active, configured).to_s.sub(%r{/\z}, "")
    return content if active == configured || configured.empty?

    content.gsub(%r{(href|src)="(#{Regexp.escape(configured)})(/)}, "\\1=\"#{active}\\3")
  end
end
