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
##   CLEAN=1 ...                                     also the two clean-ups below (with DRY_RUN=1: reported as if done)
## then: bin/rails compute_stats                     refreshes dgrp_lines.nber_phenotypes
##
## A real run lists the links it adds in <data_dir>/rebuild_phenotype_links_<date-time>.tsv (study_id,
## dgrp_line_study_id, phenotype_id), so that they can be removed again if needed: they were missing before, so
## deleting every row of these pairs restores the table as it was. It then reindexes in Solr the phenotypes whose
## links it changed (their documents hold their lines, for the correlation tool's suggestions).
##
## CLEAN=1 (2026-12-18) adds two clean-ups:
##   - is_summary: a phenotype record with is_summary null (records made before the column was filled) matches no
##     dataset, so a re-upload of its dataset would create a second record of the same name. When its dataset_id
##     names a dataset holding a column of its name (dataset_id nil: the summary; else raw_<dataset_id>) and that
##     dataset has no other record of that name, is_summary is set (true for the summary, false for a raw dataset).
##     Listed in <data_dir>/rebuild_phenotype_links_<date-time>.is_summary.tsv (phenotype_id, value set; it was null).
##   - no_value links (below) are deleted, as a re-upload of their dataset now does. Listed in
##     <data_dir>/rebuild_phenotype_links_<date-time>.removed.tsv (study_id, dgrp_line_study_id, phenotype_id): to
##     undo, insert these pairs again.
##
## Links present but not expected ("extra") are counted by kind and never deleted (except no_value with CLEAN=1):
##   no_value             the line has no value for that phenotype (or is not in its dataset)
##   unmatched_phenotype  the phenotype matches no column of pheno_json (e.g. another is_summary / dataset_id)
##   other_study          the link's line-study row belongs to another study
##   duplicate            the same (line-study row, phenotype) more than once
##   duplicate_line_study the line has several line-study rows in the study; the link is on one that is not the first
## Not linkable, also reported: columns of pheno_json without a phenotype record, and lines with values but without a
## line-study row in the study (or unknown to dgrp_lines).
desc 'Add the line-phenotype links missing after dataset re-uploads (DRY_RUN=1: report only; STUDY_IDS=1,2: these studies only; CLEAN=1: also set null is_summary and delete no_value links)'
task rebuild_phenotype_links: :environment do
  dry_run = %w[1 true yes].include?(ENV['DRY_RUN'].to_s.strip.downcase)
  clean = %w[1 true yes].include?(ENV['CLEAN'].to_s.strip.downcase)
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

  puts "rebuild_phenotype_links: #{dry_run ? 'DRY RUN (nothing is written)' : 'adding the missing links'}" +
       "#{clean ? (dry_run ? ', CLEAN (reported as if done)' : ', CLEAN: setting null is_summary, deleting no_value links') : ''}, #{study_ids.size} studies"
  added_file = removed_file = is_summary_file = nil
  if !dry_run
    stem = "rebuild_phenotype_links_#{Time.now.strftime('%Y-%m-%dT%H%M%S')}"
    added_file = Pathname.new(APP_CONFIG[:data_dir]) + "#{stem}.tsv"
    File.write(added_file, "study_id\tdgrp_line_study_id\tphenotype_id\n")
    if clean
      removed_file = Pathname.new(APP_CONFIG[:data_dir]) + "#{stem}.removed.tsv"
      File.write(removed_file, "study_id\tdgrp_line_study_id\tphenotype_id\n")
      is_summary_file = Pathname.new(APP_CONFIG[:data_dir]) + "#{stem}.is_summary.tsv"
      File.write(is_summary_file, "phenotype_id\tis_summary_set\n")
    end
  end
  totals = Hash.new(0)
  reindex_failures = []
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

    ## column names of each dataset: {[is_summary, dataset_id] => Set of names}
    h_cols = {}
    datasets.each do |_label, is_summary, dataset_id, h_data|
      cols = Set.new
      h_data.each_value{|h_line| cols.merge(h_line.keys) if h_line.is_a?(Hash)}
      cols.delete('sex')
      h_cols[[is_summary, dataset_id]] = cols
    end

    ## phenotype records, as parse_dataset finds them: (is_summary, dataset_id, name), the lowest id first. A record
    ## with is_summary null matches no dataset; with CLEAN=1 it gets the value of its dataset (see the header).
    h_pid = {}
    study_pids = []
    null_is_summary = []
    Phenotype.where(:study_id => sid).order(:id).pluck(:id, :is_summary, :dataset_id, :name).each do |id, is_summary, dataset_id, name|
      study_pids.push id
      if is_summary.nil?
        null_is_summary.push([id, dataset_id, name])
      else
        h_pid[[is_summary, dataset_id, name]] ||= id
      end
    end
    fix_is_summary = [] ## [phenotype id, value]
    null_is_summary.each do |id, dataset_id, name|
      key = [dataset_id.nil?, dataset_id, name]
      next if h_pid.key?(key) or !(h_cols[[key[0], dataset_id]] || Set.new).include?(name)
      fix_is_summary.push([id, key[0]])
      h_pid[key] = id if clean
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
    no_value_pairs = Set.new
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
        no_value_pairs << pair
      end
    end
    missing = expected - present
    nber_extra = extra.values.sum
    to_remove = clean ? no_value_pairs : Set.new

    if !dry_run and (missing.size > 0 or to_remove.size > 0 or (clean and fix_is_summary.size > 0))
      ActiveRecord::Base.transaction do
        if clean
          fix_is_summary.each{|id, val| Phenotype.where(:id => id, :is_summary => nil).update_all(:is_summary => val)}
          PhenotypeLinks.delete_links(to_remove.to_a)
        end
        PhenotypeLinks.add_links(missing.to_a)
      end
      File.open(added_file, 'a'){|f| missing.each{|dls_id, pid| f.write("#{sid}\t#{dls_id}\t#{pid}\n")}}
      if clean
        File.open(removed_file, 'a'){|f| to_remove.each{|dls_id, pid| f.write("#{sid}\t#{dls_id}\t#{pid}\n")}}
        File.open(is_summary_file, 'a'){|f| fix_is_summary.each{|id, val| f.write("#{id}\t#{val}\n")}}
      end
      ## Solr: the documents of the phenotypes whose links changed
      changed_pids = (missing.to_a + to_remove.to_a).map{|_dls_id, pid| pid}.uniq
      begin
        PhenotypeLinks.reindex(changed_pids)
        totals[:reindexed] += changed_pids.size
      rescue StandardError => e
        reindex_failures.push("study #{sid}: #{e.class}: #{e.message}")
      end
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
    totals[:removed] += to_remove.size
    totals[:studies_removed] += 1 if to_remove.size > 0
    totals[:null_is_summary] += null_is_summary.size
    totals[:fix_is_summary] += fix_is_summary.size

    if missing.size == 0 and nber_extra == 0 and no_record.empty? and nber_blocked_links == 0 and fix_is_summary.empty? and ENV['STUDY_IDS'].to_s.strip == ''
      nber_quiet += 1
      next
    end
    msg = "study #{sid}: links expected #{expected.size}, present #{present.size}, missing #{missing.size}" +
          (dry_run ? '' : " (#{missing.size} added)") +
          ", extra #{nber_extra} (#{extra_kinds.map{|k| "#{k} #{extra[k]}"}.join(', ')})" +
          (clean ? ", no_value links #{dry_run ? 'to delete' : 'deleted'} #{to_remove.size}" : '')
    if fix_is_summary.size > 0
      msg += "; is_summary null #{fix_is_summary.size} (#{fix_is_summary.first(examples).map{|id, val| "#{id} -> #{val}"}.join(', ')}" +
             "#{fix_is_summary.size > examples ? ', ...' : ''}): #{clean ? (dry_run ? 'to set, links counted as if set' : 'set') : 'set by CLEAN=1'}"
    end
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
  puts "phenotype records with is_summary null #{totals[:null_is_summary]}, of which matching a column of their dataset #{totals[:fix_is_summary]}" +
       (clean ? '' : ' (CLEAN=1 sets them)')
  if dry_run
    puts "DRY RUN: nothing written. Without DRY_RUN=1 the task adds the #{totals[:missing]} missing links" +
         (clean ? ", deletes #{totals[:removed]} no_value links and sets is_summary on #{totals[:fix_is_summary]} phenotypes." : '. Extra links are only reported.')
  else
    puts "Added #{totals[:missing]} links in #{totals[:studies_missing]} studies, listed in #{added_file}." +
         (clean ? " Deleted #{totals[:removed]} no_value links in #{totals[:studies_removed]} studies, listed in #{removed_file}; is_summary set on #{totals[:fix_is_summary]} phenotypes, listed in #{is_summary_file}." :
                  ' Extra links were reported, not deleted.')
    begin
      Sunspot.commit if totals[:reindexed] > 0
      puts "Solr: #{totals[:reindexed]} phenotypes reindexed" + (reindex_failures.empty? ? '' : ", FAILED for #{reindex_failures.size} studies (#{reindex_failures.first(3).join('; ')}): run bin/rails \"sunspot:reindex[500,Phenotype]\"")
    rescue StandardError => e
      puts "Solr: commit FAILED (#{e.class}: #{e.message}): run bin/rails \"sunspot:reindex[500,Phenotype]\""
    end
    puts "Now run: bin/rails compute_stats   (refreshes dgrp_lines.nber_phenotypes, shown on /dgrp_lines)" if totals[:missing] > 0 or totals[:removed] > 0
  end
end
