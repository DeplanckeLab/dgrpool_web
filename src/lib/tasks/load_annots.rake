desc '####################### load_annots'
task load_annots: :environment do
  puts 'Executing...'

  annot_file = Pathname.new(APP_CONFIG[:data_dir]) + 'dgrp3.annot.txt.gz' # DGRP3: was 'dgrp.fb557.annot.txt.gz' (dm6, SnpEff 5.4 / FlyBase r6.64)

  ## DGRP3 full panel (6.0M snps x 1,444-character geno_string): the previous version loaded every Snp object (Snp.all)
  ## and saved them one by one, which took ~45 GB of memory. Only identifier -> id is kept in memory now, and the
  ## annotations are written in batches; the JSON built for each variant is unchanged, and a row is only written when
  ## its annots_json differs (as before), so the task can be rerun.
  puts "Load snps..."
  h_ids = {}
  Snp.pluck(:identifier, :id).each{|identifier, id| h_ids[identifier] = id}

  conn = ActiveRecord::Base.connection
  batch = {}
  nb_lines = 0
  nb_updated = 0
  flush = lambda do
    return if batch.empty?
    values = batch.map{|id, json| "(#{id.to_i}, #{conn.quote(json)})"}.join(",")
    nb_updated += conn.update("UPDATE snps SET annots_json = v.annots_json FROM (VALUES #{values}) AS v(id, annots_json) " \
                              "WHERE snps.id = v.id AND snps.annots_json IS DISTINCT FROM v.annots_json")
    batch = {}
  end

  puts "Update annotations..."
  File.open(annot_file, 'rb') do |file|
    Zlib::GzipReader.wrap(file) do |gz|
      gz.each_line do |l|
        t = l.split("\t")
        if snp_id = h_ids[t[0]]
          ## the parsing itself is Basic.parse_snp_annots, which the GWAS page index (GwasIndex) also uses on the
          ## same two columns of the GWAS result files, so the index and the loaded annotations cannot drift apart
          batch[snp_id] = Basic.parse_snp_annots(t[2], t[3]).to_json ## a variant listed twice: the last line wins, as before
          flush.call if batch.size >= 5000
        end
        nb_lines += 1
        puts "#{nb_lines} lines read, #{nb_updated} snps updated" if nb_lines % 500000 == 0
      end
    end
  end
  flush.call
  puts "Done: #{nb_lines} lines read, #{nb_updated} snps updated"
end
