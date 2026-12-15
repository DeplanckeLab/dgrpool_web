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
          h = {:transcript_annot=> {}, :binding_site_annot => {}}
          t[2].split(",").each do |e|
            if m = e.match(/^(\w+)\[(.+)\]$/)
              if m[1] == 'TranscriptAnnot'
                l = m[2].split(";")
                l.each do |e2|
                  if m2 = e2.match(/^(\w+)\((.+)\)$/)
                    l2 = m2[2].split("|")
                    h[:transcript_annot][m2[1]] ||= {}
                    h[:transcript_annot][m2[1]][l2[5]] ||= []
                    h[:transcript_annot][m2[1]][l2[5]].push l2[8] if !h[:transcript_annot][m2[1]][l2[5]].include? l2[8]
                  end
                end
              end
            end
          end
          if t[3] != '-'
            t[3].split(";").each do |e|
              if m = e.match(/^\((.+)\)$/)
                t2 = m[1].split("|")
                h[:binding_site_annot][t2[0]]||={}
                h[:binding_site_annot][t2[0]][t2[1]]||=[]
                h[:binding_site_annot][t2[0]][t2[1]].push t2[2] if !h[:binding_site_annot][t2[0]][t2[1]].include? t2[2]
              end
            end
          end
          batch[snp_id] = h.to_json ## a variant listed twice: the last line wins, as before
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
