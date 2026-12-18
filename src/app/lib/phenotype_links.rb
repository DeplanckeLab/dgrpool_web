require 'set'

## Links between lines and phenotypes: table dgrp_line_studies_phenotypes, the has_and_belongs_to_many of DgrpLineStudy
## and Phenotype. The line pages ("N phenotypes associated"), DgrpLine.nber_phenotypes (rake compute_stats), the
## correlation tool (lines in common) and the Solr index of the phenotypes (dgrp_line_ids) read them.
##
## The rule: the DgrpLineStudy of a line is linked to a phenotype of a dataset when the line has at least one non-nil
## value in that phenotype's column of that dataset. The data is the study's pheno_json, 'summary' => {line => {'sex'
## => [...], name => [values]}} and 'raw' => {raw_id => {line => ...}}. A dataset's phenotypes are the records with its
## study_id, is_summary, dataset_id (nil for the summary) and name, as parse_dataset creates them.
## Used by studies#parse_dataset and by rake rebuild_phenotype_links.
module PhenotypeLinks

  TABLE = 'dgrp_line_studies_phenotypes'
  SLICE = 5000 ## rows per INSERT / DELETE statement

  class << self

    ## {name => Phenotype} of one dataset; the lowest id when a name has several records
    def dataset_phenotypes(study_id, is_summary, dataset_id, names = nil)
      rel = Phenotype.where(:study_id => study_id, :is_summary => is_summary, :dataset_id => dataset_id)
      rel = rel.where(:name => names) if names
      h = {}
      rel.order(:id).each{|p| h[p.name] ||= p}
      h
    end

    ## {line name => id of its DgrpLineStudy in the study}; the lowest id when a line has several
    def study_dgrp_line_studies(study_id)
      h = {}
      DgrpLineStudy.joins(:dgrp_line).where(:study_id => study_id).order(:id).pluck('dgrp_lines.name', :id).each{|n, id| h[n] ||= id}
      h
    end

    ## true when a column of a line holds at least one non-nil value
    def value?(vals)
      vals.is_a?(Array) ? vals.compact.size > 0 : !vals.nil?
    end

    ## links one dataset should have: Set of [dgrp_line_study_id, phenotype_id]
    ## h_data: the dataset (pheno_json format); h_phenotype_ids: {name => phenotype id}; h_dls: {line name =>
    ## dgrp_line_study id}. Each (line name, phenotype id) left out for want of a DgrpLineStudy is yielded, if a block is given.
    def expected_links(h_data, h_phenotype_ids, h_dls)
      links = Set.new
      (h_data || {}).each do |line_name, h_line|
        next if !h_line.is_a?(Hash)
        dls_id = h_dls[line_name]
        h_line.each do |name, vals|
          next if name == 'sex' or !(pid = h_phenotype_ids[name]) or !value?(vals)
          if dls_id
            links << [dls_id, pid]
          elsif block_given?
            yield line_name, pid
          end
        end
      end
      links
    end

    ## existing links of these phenotypes: Array of [dgrp_line_study_id, phenotype_id, study_id of the DgrpLineStudy],
    ## one per row (rows repeated in the table are repeated here)
    def links_of_phenotypes(phenotype_ids)
      ids = phenotype_ids.map(&:to_i).uniq
      return [] if ids.empty?
      ActiveRecord::Base.connection.select_rows(
        "SELECT j.dgrp_line_study_id, j.phenotype_id, d.study_id FROM #{TABLE} j " \
        "JOIN dgrp_line_studies d ON d.id = j.dgrp_line_study_id WHERE j.phenotype_id IN (#{ids.join(',')})"
      ).map{|a, b, c| [a.to_i, b.to_i, (c.nil? ? nil : c.to_i)]}
    end

    ## links: Enumerable of [dgrp_line_study_id, phenotype_id]
    def add_links(links)
      links.each_slice(SLICE) do |sl|
        ActiveRecord::Base.connection.execute("INSERT INTO #{TABLE} (dgrp_line_study_id, phenotype_id) VALUES " +
                                              sl.map{|a, b| "(#{a.to_i},#{b.to_i})"}.join(','))
      end
    end

    ## deletes every row of these pairs
    def delete_links(links)
      links.each_slice(SLICE) do |sl|
        ActiveRecord::Base.connection.execute("DELETE FROM #{TABLE} WHERE (dgrp_line_study_id, phenotype_id) IN (" +
                                              sl.map{|a, b| "(#{a.to_i},#{b.to_i})"}.join(',') + ")")
      end
    end

    ## Solr: the phenotype documents store the lines of each phenotype (dgrp_line_ids, has_dgrp_line_studies, used by
    ## the correlation tool's phenotype suggestions) and its study's status and authors. Saving a phenotype reindexes
    ## it, but changing its links does not: callers reindex the phenotypes whose links they changed. No commit here: a
    ## web request commits at its end (sunspot_rails), a rake task calls Sunspot.commit.
    def reindex(phenotype_ids)
      ids = phenotype_ids.map(&:to_i).uniq
      ids.each_slice(500){|sl| Sunspot.index(Phenotype.where(:id => sl).includes(:study, :dgrp_line_studies).to_a)}
      ids.size
    end

    ## studies#parse_dataset (integrate): makes the links of one dataset's phenotypes match its data, for every line
    ## of the study (the first DgrpLineStudy of each line). Adds the missing links, removes those to lines without a
    ## value. Links to other phenotypes, and links of these phenotypes to other studies' rows, are not touched.
    ## h_phenotypes: {name => Phenotype} of the dataset; h_data: the uploaded data. Returns {:added => n, :removed => n}
    def sync_dataset(study_id, h_phenotypes, h_data)
      h_dls = study_dgrp_line_studies(study_id)
      dls_ids = h_dls.values.to_set
      h_phenotype_ids = h_phenotypes.transform_values(&:id)
      existing = Set.new
      links_of_phenotypes(h_phenotype_ids.values).each{|dls_id, pid, _| existing << [dls_id, pid] if dls_ids.include?(dls_id)}
      expected = expected_links(h_data, h_phenotype_ids, h_dls)
      to_add = expected - existing
      to_del = existing - expected
      ActiveRecord::Base.transaction do
        delete_links(to_del)
        add_links(to_add)
      end
      {:added => to_add.size, :removed => to_del.size}
    end

  end
end
