module ReleasesHelper
  ## Tags and attributes the Trix editor produces (file attachments are disabled in the form).
  DESCRIPTION_TAGS = %w(div p br strong b em i del s u a h1 h2 h3 blockquote pre code ul ol li).freeze
  DESCRIPTION_ATTRIBUTES = %w(href).freeze

  ## Descriptions written before the rich-text editor are plain text: they have no HTML tags.
  def release_description_html?(text)
    text.to_s.match?(/<\/?(#{DESCRIPTION_TAGS.join('|')})\b/i)
  end

  ## HTML of a description, for display and to load into the editor.
  def release_description_html(text)
    return "" if text.blank?
    if release_description_html?(text)
      sanitize(text, :tags => DESCRIPTION_TAGS, :attributes => DESCRIPTION_ATTRIBUTES)
    else
      simple_format(text)
    end
  end

  def release_description(release)
    return nil if release.description.blank?
    content_tag(:div, release_description_html(release.description), :class => "trix-content")
  end
end
