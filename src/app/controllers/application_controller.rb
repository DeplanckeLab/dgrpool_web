class ApplicationController < ActionController::Base
  helper_method :admin?,  :curator?, :accessible?, :plain_text_file?, :analytics_off?
  before_action :init_var, :init_session
       

  before_action :configure_permitted_parameters, if: :devise_controller?
  
  def admin_emails
    return ENV['ADMIN_EMAILS'].to_s.split(/\s*[,;]\s*/)
  end

  def curator_emails
    return ENV['CURATOR_EMAILS'].to_s.split(/\s*[,;]\s*/)
  end


  def admin?
    current_user and admin_emails.include?(current_user.email)
  end

  def is_admin? u
    u and admin_emails.include?(u.email)
  end
  
  def curator?
    current_user and (curator_emails.include?(current_user.email) or admin_emails.include?(current_user.email))
  end

  def is_curator? u
    u and curator_emails.include?(u.email)
  end
  
  def authorize_admin
  #  logger.debug "IP:" + ip_restricted_access(nil, request).to_json
    if !admin? #and ip_restricted_access(nil, request) != true
      redirect_to unauthorized_path
    end
  end
  
  def authorize_curator
    if !curator? #and ip_restricted_access(nil, request) != true
      redirect_to unauthorized_path
    end
  end
    
  def accessible? e
    admin? or (e and ((current_user and (e.user_id == current_user.id))))
  end

  def create_key m, n
    tmp_key = Array.new(n){[*'0'..'9', *'a'..'z'].sample}.join
    while m.where(:key => tmp_key).count > 0
      tmp_key = Array.new(n){[*'0'..'9', *'a'..'z'].sample}.join
    end
    return tmp_key
  end

  ## Google Analytics is on by default. A visitor turns it off on the privacy page (HomeController#set_analytics): for
  ## this browser (cookie dgrpool_analytics=off) and, when logged in, for the account (users.analytics_opt_out), which
  ## then applies wherever the user logs in. Either one turns it off.
  ANALYTICS_COOKIE = 'dgrpool_analytics'

  def analytics_off_in_browser?
    cookies[ANALYTICS_COOKIE] == 'off'
  end

  def analytics_off?
    analytics_off_in_browser? or (current_user and current_user.analytics_opt_out)
  end

  def init_var
    @h_legend = {:sex => {'F' => "Female", 'M' => "Male", 'NA' => "Unclassified sex"}}
    @h_sex_color = {'F' => '#F28C28', 'M' => '#0E4C92', 'NA' => '#CCCC77'}
    @chr = ["2L", "2R", "3R", "3L", "X", "4"]
    @list_sum_types = ['mean', 'median', 'variance', 'standard deviation', 'standard error', 'coefficient of variation']
  end

  def init_session
     session[:gs_settings]||={:limit => 10, :free_text => '', :search_view_type => 'list'}
     session[:vs_settings]||={:limit => 10, :free_text => '', :search_view_type => 'list'}
     session[:history]||=[]
#     session[:filter_gene_id]||=''
     session[:filter_gene_name]||=''
     session[:filter_by_pos]||=''
     session[:filter_binding_site]||=''
     session[:filter_involved_binding_site]||='0'
     session[:filter_variant_impact]||=''
  end

  ## user result directories in data/tmp are named by a SHA-256 hex digest (see Basic.compute_correlation)
  def valid_md5?(s)
    s.is_a?(String) and s.match?(/\A\h{64}\z/)
  end

  ## a single path component: no separators, no "..", no null byte
  def safe_path_component?(s)
    s.is_a?(String) and s != '' and s != '.' and s != '..' and !s.match?(/[\/\\\0]/)
  end

  VALID_SEX = ['F', 'M', 'NA'].freeze

  ## filters of the GWAS filter panel, as GwasIndex reads them. The gene filter looked a gene up by name and compared
  ## its id, so a name the genes table does not know kept no row: :gene_unknown says so.
  def gwas_filters
    name = session[:filter_gene_name].to_s
    ## a position that cannot be read keeps no row, and the filter panel says so (phenotypes/_filter_gwas)
    @filter_pos_error = (Basic.parse_position(session[:filter_by_pos]) == false)
    {
      :gene_name => name,
      :gene_unknown => (name != '' and !Gene.where(:name => name).exists?),
      :impact => session[:filter_variant_impact].to_s,
      :binding_site => session[:filter_binding_site].to_s,
      :involved_binding_site => session[:filter_involved_binding_site].to_s,
      :by_pos => session[:filter_by_pos].to_s
    }
  end

  ## what the GWAS tab shows for one result file: the rows it displays (at most 1,000), the number of rows of the file
  ## and the number of them the filters keep, and the gene and binding-site names of the filter menus. Everything but
  ## the displayed rows comes from the index of the file (GwasIndex), so neither the whole file nor the annotation of
  ## all its variants is read at every request.
  def gwas_top_results(annot_path, filters, h_var_type_impacts)
    index = GwasIndex.for(annot_path, h_var_type_impacts, logger)
    kept, row_numbers = (filters[:gene_unknown]) ? [0, []] : index.select(filters)
    {:n_rows => index.n_rows, :kept => kept, :rows => GwasIndex.read_rows(annot_path, row_numbers),
     :genes => index.genes, :binding_sites => index.binding_sites}
  end

  ## genes of the GWAS gene filter: the records of the genes table for the gene names of the result files, one per name
  def gwas_filter_genes(gene_names)
    return [] if gene_names.empty?
    Gene.where(:name => gene_names).to_a.uniq{|g| g.name}
  end

  ## annotations (snps.annots_json) of the variants the GWAS table displays, for the pop-ups of its rows. A variant
  ## missing from the snps table, or without annotation, has no entry, as before.
  def gwas_displayed_annots(h_gwas_results)
    identifiers = h_gwas_results.values.flatten(1).map{|t| t[2]}.uniq
    h_snps = {}
    return h_snps if identifiers.empty?
    Snp.where(:identifier => identifiers).pluck(:identifier, :annots_json).each do |identifier, annots_json|
      h_snps[identifier] = (annots_json) ? Basic.safe_parse_json(annots_json, nil) : nil
    end
    h_snps
  end

  def plain_text_file?(content)
    sample = content[0, 1024]
    non_text_bytes = sample.each_byte.count { |byte| byte < 9 || (byte > 13 && byte < 32) || byte > 126 }
    
    # Consider the file as plain text if less than 5% of the bytes are non-text
    non_text_bytes.to_f / sample.size < 0.05
  end
  
  protected
  
  def configure_permitted_parameters
    devise_parameter_sanitizer.permit(:sign_up) { |u| u.permit(:name, :email, :password)}
    
    devise_parameter_sanitizer.permit(:account_update) { |u| u.permit(:name, :email, :password, :current_password)}
  end
  
end
