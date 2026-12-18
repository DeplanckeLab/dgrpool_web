## One-off repair (2026-12-18) of the line <-> phenotype links (table dgrp_line_studies_phenotypes, see
## app/lib/phenotype_links.rb). Until then, studies#parse_dataset linked a phenotype only to the lines that were new to
## the dataset, so after a re-upload with new columns the lines already in the dataset had no link to them. The line
## pages ("N phenotypes associated"), dgrp_lines.nber_phenotypes and the correlation tool undercount.
##
## For each study, the expected links are recomputed from the study's pheno_json (the data the site shows and computes
## from; the uploaded files on disk are only an archive of the uploads), with the rule and the phenotype records of
## parse_dataset: a line is linked to a phenotype of a dataset (study_id, is_summary, dataset_id, name) when it has at
## least one non-nil value in that column. One study at a time; each study's links are added in one transaction, so
## the task can be stopped and rerun.
##
##   DRY_RUN=1 bin/rails rebuild_phenotype_links     report only, writes nothing
##   bin/rails rebuild_phenotype_links               adds the missing links
##   STUDY_IDS=261,265 ...                           only these studies
## then: bin/rails compute_stats                     refreshes dgrp_lines.nber_phenotypes
##
## A real run lists the links it adds in <data_dir>/rebuild_phenotype_links_<date-time>.tsv (study_id,
## dgrp_line_study_id, phenotype_id), so that they can be removed again if needed: they were missing before, so
## deleting every row of these pairs restores the table as it was.
##
## Links present but not expected ("extra") are counted by kind and never deleted:
##   no_value             the line has no value for that phenotype (or is not in its dataset)
##   unmatched_phenotype  the phenotype matches no column of pheno_json (e.g. another is_summary / dataset_id)
##   other_study          the link's line-study row belongs to another study
##   duplicate            the same (line-study row, phenotype) more than once
##   duplicate_line_study the line has several line-study rows in the study; the link is on one that is not the first
## Not linkable, also reported: columns of pheno_json without a phenotype record, and lines with values but without a
## line-study row in the study (or unknown to dgrp_lines).
desc 'Add the line-phenotype links missing after dataset re-uploads (DRY_RUN=1: report only; STUDY_IDS=1,2: these studies only)'
task rebuild_phenotype_links: :environment do
  dry_run = %w[1 true yes].include?(ENV['DRY_RUN'].to_s.strip.downcase)
  extra_kinds = %w[no_value unmatched_phenotype other_study duplicate duplicate_line_study]
  examples = 5 ## names listed per study for the unlinkable columns and lines

  h_line_name = {}
  DgrpLine.pluck(:id, :name).each{|id, n| h_line_name[id] = n}
  known_lines = h_line_name.values.to_set

  study_ids = Study.order(:id).pluck(:id)
  if ENV['STUDY_IDS'].to_s.strip != ''
    asked = ENV['STUDY_IDS'].split(/[\s,]+/).reject(&:empty?).map{|e| Integer(e)}
    unknown = asked - study_ids
    abort "rebuild_phenotype_links: no study #{unknown.join(', ')}" if unknown.size > 0
    study_ids = asked
  end

  puts "rebuild_phenotype_links: #{dry_run ? 'DRY RUN (nothing is written)' : 'adding the missing links'}, #{study_ids.size} studies"
  added_file = nil
  if !dry_run
    added_file = Pathname.new(APP_CONFIG[:data_dir]) + "rebuild_phenotype_links_#{Time.now.strftime('%Y-%m-%dT%H%M%S')}.tsv"
    File.write(added_file, "study_id\tdgrp_line_study_id\tphenotype_id\n")
  end
  totals = Hash.new(0)
  nber_quiet = 0
  study_ids.each do |sid|
    ## this study's data only (pheno_json can be several MB)
    h_pheno = Basic.safe_parse_json(Study.where(:id => sid).pick(:pheno_json).to_s, {})
    h_pheno = {} if !h_pheno.is_a?(Hash)
    datasets = [] ## [label, is_summary, dataset_id, data]
    datasets.push(['summary', true, nil, h_pheno['summary']]) if h_pheno['summary'].is_a?(Hash)
    if h_pheno['raw'].is_a?(Hash)
      h_pheno['raw'].keys.sort_by(&:to_i).each{|k| datasets.push(["raw_#{k}", false, k.to_i, h_pheno['raw'][k]]) if h_pheno['raw'][k].is_a?(Hash)}
    end
    h_pheno = nil

    ## line-study rows: parse_dataset links the first one (lowest id) of each line
    h_dls = {}
    dup_dls = Set.new
    DgrpLineStudy.where(:study_id => sid).order(:id).pluck(:id, :dgrp_line_id).each do |id, line_id|
      name = h_line_name[line_id]
      if h_dls[name]
        dup_dls << id
      else
        h_dls[name] = id
      end
    end

    ## phenotype records, as parse_dataset finds them: (is_summary, dataset_id, name), the lowest id first
    h_pid = {}
    study_pids = []
    Phenotype.where(:study_id => sid).order(:id).pluck(:id, :is_summary, :dataset_id, :name).each do |id, is_summary, dataset_id, name|
      study_pids.push id
      h_pid[[is_summary, dataset_id, name]] ||= id
    end

    expected = Set.new
    matched_pids = Set.new
    no_record = []
    blocked_lines = Set.new
    unknown_lines = Set.new
    nber_blocked_links = 0
    datasets.each do |label, is_summary, dataset_id, h_data|
      h_phenotype_ids = {}
      h_data.each_value do |h_line|
        next if !h_line.is_a?(Hash)
        h_line.each_key do |name|
          next if name == 'sex' or h_phenotype_ids.key?(name)
          h_phenotype_ids[name] = h_pid[[is_summary, dataset_id, name]]
        end
      end
      h_phenotype_ids.each{|name, pid| no_record.push("#{label}/#{name}") if !pid}
      h_phenotype_ids.compact!
      matched_pids.merge(h_phenotype_ids.values)
      links = PhenotypeLinks.expected_links(h_data, h_phenotype_ids, h_dls) { |line_name, _pid|
        nber_blocked_links += 1
        (known_lines.include?(line_name) ? blocked_lines : unknown_lines) << line_name
      }
      expected.merge(links)
    end
    datasets = nil

    ## existing links of this study's phenotypes
    present = Set.new
    extra = Hash.new(0)
    PhenotypeLinks.links_of_phenotypes(study_pids).each do |dls_id, pid, dls_study_id|
      pair = [dls_id, pid]
      if dls_study_id != sid
        extra['other_study'] += 1
      elsif expected.include?(pair)
        if present.include?(pair)
          extra['duplicate'] += 1
        else
          present << pair
        end
      elsif !matched_pids.include?(pid)
        extra['unmatched_phenotype'] += 1
      elsif dup_dls.include?(dls_id)
        extra['duplicate_line_study'] += 1
      else
        extra['no_value'] += 1
      end
    end
    missing = expected - present
    nber_extra = extra.values.sum

    if !dry_run and missing.size > 0
      ActiveRecord::Base.transaction do
        PhenotypeLinks.add_links(missing.to_a)
      end
      File.open(added_file, 'a'){|f| missing.each{|dls_id, pid| f.write("#{sid}\t#{dls_id}\t#{pid}\n")}}
    end

    totals[:studies] += 1
    totals[:expected] += expected.size
    totals[:present] += present.size
    totals[:missing] += missing.size
    totals[:studies_missing] += 1 if missing.size > 0
    totals[:extra] += nber_extra
    extra_kinds.each{|k| totals["extra_#{k}"] += extra[k]}
    totals[:no_record] += no_record.size
    totals[:blocked_lines] += blocked_lines.size
    totals[:blocked_links] += nber_blocked_links
    totals[:unknown_lines] += unknown_lines.size

    if missing.size == 0 and nber_extra == 0 and no_record.empty? and nber_blocked_links == 0 and ENV['STUDY_IDS'].to_s.strip == ''
      nber_quiet += 1
      next
    end
    msg = "study #{sid}: links expected #{expected.size}, present #{present.size}, missing #{missing.size}" +
          (dry_run ? '' : " (#{missing.size} added)") +
          ", extra #{nber_extra} (#{extra_kinds.map{|k| "#{k} #{extra[k]}"}.join(', ')})"
    msg += "; columns without a phenotype record #{no_record.size} (#{no_record.first(examples).join(', ')}#{no_record.size > examples ? ', ...' : ''})" if no_record.size > 0
    if nber_blocked_links > 0
      msg += "; lines with values but no line-study row #{blocked_lines.size} (#{blocked_lines.first(examples).join(', ')}#{blocked_lines.size > examples ? ', ...' : ''})" if blocked_lines.size > 0
      msg += "; lines unknown to dgrp_lines #{unknown_lines.size} (#{unknown_lines.first(examples).join(', ')}#{unknown_lines.size > examples ? ', ...' : ''})" if unknown_lines.size > 0
      msg += ": #{nber_blocked_links} links not possible"
    end
    puts msg
  end

  puts "#{totals[:studies]} studies (#{nber_quiet} with nothing to report): links expected #{totals[:expected]}, present #{totals[:present]}, " \
       "missing #{totals[:missing]} in #{totals[:studies_missing]} studies, extra #{totals[:extra]} " \
       "(#{extra_kinds.map{|k| "#{k} #{totals["extra_#{k}"]}"}.join(', ')}); columns without a phenotype record #{totals[:no_record]}; " \
       "lines without a line-study row #{totals[:blocked_lines]}, unknown lines #{totals[:unknown_lines]} (#{totals[:blocked_links]} links not possible)"
  if dry_run
    puts "DRY RUN: nothing written. Without DRY_RUN=1 the task adds the #{totals[:missing]} missing links. Extra links are only reported."
  else
    puts "Added #{totals[:missing]} links in #{totals[:studies_missing]} studies, listed in #{added_file}. Extra links were reported, not deleted."
    puts "Now run: bin/rails compute_stats   (refreshes dgrp_lines.nber_phenotypes, shown on /dgrp_lines)" if totals[:missing] > 0
  end
end
