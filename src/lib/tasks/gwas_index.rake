desc '####################### gwas_index: index of the GWAS result files, read by the GWAS page (see GwasIndex)'
## Builds <file>.idx.gz next to every <job>.glm.*.top_0.001.annot.tsv.gz of the GWAS folder. The page builds the
## index of a file by itself the first time it shows it (4 to 6 s for the largest files), so this task is only there
## to do it in advance, after new results have been uploaded:
##   bin/rails gwas_index                        the folder <data_dir>/gwas
##   GWAS_DIR=/data/dgrpool/gwas_dgrp3_full bin/rails gwas_index
##   FORCE=1 bin/rails gwas_index                rebuild the indexes that are already up to date
## It only writes the .idx.gz files, so it can run while the site is up.
task gwas_index: :environment do
  dir = Pathname.new(ENV['GWAS_DIR'] || (Pathname.new(APP_CONFIG[:data_dir]) + 'gwas'))
  abort "no such folder: #{dir}" if !dir.directory?
  h_var_type_impacts = {}
  VarType.all.each{|vt| h_var_type_impacts[vt.name] = vt.impact}
  abort "the var_types table is empty: load it first (rake load_var_types)" if h_var_type_impacts.empty?
  digest = GwasIndex.var_types_digest(h_var_type_impacts)

  files = Dir.glob(dir + '*.top_0.001.annot.tsv.gz').sort
  puts "#{files.size} result files in #{dir} (var_types #{h_var_type_impacts.size}, digest #{digest})"
  built = kept = failed = 0
  started = Time.now
  files.each_with_index do |file, i|
    path = Pathname.new(file)
    idx_path = GwasIndex.index_path(path)
    begin
      if !ENV['FORCE'] and File.exist?(idx_path)
        index = GwasIndex.read(idx_path) rescue nil
        if index and index.current?(path.stat, digest)
          kept += 1
          next
        end
      end
      index = GwasIndex.build(path, h_var_type_impacts, path.stat, digest)
      if index.write(idx_path)
        built += 1
      else
        failed += 1
        puts "  FAILED to write #{idx_path}"
      end
    rescue StandardError => e
      failed += 1
      puts "  FAILED #{path.basename}: #{e.class}: #{e.message}"
    ensure
      puts "#{i + 1}/#{files.size}: #{built} built, #{kept} up to date, #{failed} failed (#{(Time.now - started).round} s)" if (i + 1) % 200 == 0
    end
  end
  puts "Done: #{built} built, #{kept} up to date, #{failed} failed, in #{(Time.now - started).round} s"
end
