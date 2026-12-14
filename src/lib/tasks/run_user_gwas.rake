desc '####################### run_gwas'
task run_gwas: :environment do
  puts 'Executing...'


  while(1) do

    data_dir = Pathname.new(APP_CONFIG[:data_dir])
    tmp_dir = data_dir + 'tmp'

    md5s =  Dir.entries(tmp_dir).map{|e| m = e.match(/(\w+)\.tmp/); ((m and m[1]) ? m[1] : nil)}.compact.select{|e| File.exist?(tmp_dir + e + 'output.json')  and !File.exist?(tmp_dir + e + 'gwas_output.json')}.sort{|a, b| File.ctime(tmp_dir + (a + '.tmp')) <=> File.ctime(tmp_dir + (b + '.tmp'))}
              #.sort{|a, b| File.ctime(tmp_dir + a + 'output.json') <=> File.ctime(tmp_dir + b + 'output.json')}# or File.size(tmp_dir + e + 'gwas_output.json') < 80
                                                                                                                                                                  
#    puts md5s
#    exit
#    md5s = Dir.entries(tmp_dir).map{|e| m = e.match(/(\w+)\.tmp/); ((m and m[1]) ? m[1] : nil)}.compact.select{|e| File.exist?(tmp_dir + e) and !File.exist?(tmp_dir + e + 'gwas_output.json')}
    
    
#    md5s.each do |md5|
    if md5s.size > 0
      md5 = md5s.first
      puts md5
      tmp_file = tmp_dir + "#{md5}.tmp"
      output_dir =  tmp_dir + md5
      #   export_mean_file = data_dir + 'export_mean.tsv'
      #   t_header[0] = 'DGRP'
      #   if !File.exist? tmp_file
      #     File.open(tmp_file, 'w') do |f|
      #       f.write(t_header.join("\t") + "\n" )
      #       f.write(content)
      #     end
      #   end
      if File.exist? tmp_file
        # DGRP3: DGRP2+DGRP3 call set on dm6 (1,444 lines since the full-panel switch; 416 before), its covariates and annotation
        plink_file = data_dir + 'dgrp3.gwas' # DGRP3: was 'dgrp2.filtered.fastlmm'
        cov_file = data_dir + "dgrp3.cov.tsv" # DGRP3: was "dgrp.cov.tsv"
        annot_file = data_dir + "dgrp3.annot.txt.gz" # DGRP3: was "dgrp.fb557.annot.txt.gz"
        File.delete(output_dir + "done") if File.exist?(output_dir + "done")
        # DGRP3 full panel: record which genotypes this run uses (Basic.requeue_legacy_user_gwas recomputes the results
        # if they change)
        File.write(output_dir + Basic::GENOTYPE_STAMP_FILE, "#{Basic.genotype_stamp}\n")
        #      1. [Required] Path to phenotype file
        #      2. [Required] Path to PLINK genotype file prefix (bed)
        #3. [Required] Path to covariate file
        #4. [Required] Path to annotation file
        #5. [Required] Output folder path
        #6. [Required] Number of threads
        #7. [Required] Minimum genotyping ratio
        #8. [Required] Minimum MAF
        #9. [Required] Filtering threshold for p-value
        #10. [Optional] Name of phenotype to load (if file contains multiple phenotypes)
        # DGRP3: MAF 0.05 (was 0.01). The new bed is not pre-filtered, so --maf now really applies; 0.05 matches the precomputed GWAS.
        cmd = "/usr/bin/Rscript ./lib/running_GWAS_user.R #{tmp_file} #{plink_file} #{cov_file} #{annot_file} #{output_dir} 2 0.2 0.05 0.001 1> #{output_dir + "gwas_output.json"} 2> #{output_dir + "gwas_output.err"}"
        puts "CMD: " + cmd
        `#{cmd}`
        
        `touch #{output_dir + "done"}`
      end
    end
     sleep(1)

  end
end

