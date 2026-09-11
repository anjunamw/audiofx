function ln10()      { return 2.302585092994046 }
function log10(x)    { return log(x) / ln10() }
function sinh_fn(x)  { return (exp(x) - exp(-x)) / 2 }
function asinh_fn(x) { return log(x + sqrt(x*x + 1)) }
function trim(s)     { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
function strip_q(s)  { sub(/^"/, "", s); sub(/"$/, "", s); return s }
function xml_esc(s,  r, i, c) {
    r = ""
    for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "&")       r = r "&amp;"
        else if (c == "<")  r = r "&lt;"
        else if (c == ">")  r = r "&gt;"
        else                r = r c
    }
    return r
}
function mag_db(f, fs, ftype, f0, g, bw,
                omega0, A, sqrtA, sin0, cos0, alpha,
                b0, b1, b2, a0, a1, a2,
                omega, c1, s1, c2, s2, nr, ni, dr, di, m2) {
    if (f0 <= 0)      f0 = 1
    if (fs <= 0)      fs = 48000
    if (bw <= 0.001)  bw = 0.001
    omega0 = 2 * 3.141592653589793 * f0 / fs
    if (omega0 >= 3.141) omega0 = 3.141
    if (omega0 <= 1e-7)  omega0 = 1e-7
    sin0  = sin(omega0)
    cos0  = cos(omega0)
    A     = exp(g * ln10() / 40)
    alpha = sin0 * sinh_fn((log(2) / 2) * bw * omega0 / sin0)
    if (ftype == "parametric") {
        b0 = 1 + alpha*A; b1 = -2*cos0; b2 = 1 - alpha*A
        a0 = 1 + alpha/A; a1 = -2*cos0; a2 = 1 - alpha/A
    } else if (ftype == "low_shelf" || ftype == "resonant_low_shelf") {
        sqrtA = sqrt(A)
        b0 =  A * ((A+1) - (A-1)*cos0 + 2*sqrtA*alpha)
        b1 =  2*A * ((A-1) - (A+1)*cos0)
        b2 =  A * ((A+1) - (A-1)*cos0 - 2*sqrtA*alpha)
        a0 = (A+1) + (A-1)*cos0 + 2*sqrtA*alpha
        a1 = -2 * ((A-1) + (A+1)*cos0)
        a2 = (A+1) + (A-1)*cos0 - 2*sqrtA*alpha
    } else if (ftype == "high_shelf" || ftype == "resonant_high_shelf") {
        sqrtA = sqrt(A)
        b0 =  A * ((A+1) + (A-1)*cos0 + 2*sqrtA*alpha)
        b1 = -2*A * ((A-1) + (A+1)*cos0)
        b2 =  A * ((A+1) + (A-1)*cos0 - 2*sqrtA*alpha)
        a0 = (A+1) - (A-1)*cos0 + 2*sqrtA*alpha
        a1 =  2 * ((A-1) - (A+1)*cos0)
        a2 = (A+1) - (A-1)*cos0 - 2*sqrtA*alpha
    } else if (ftype == "low_pass" || ftype == "resonant_low_pass") {
        b0 = (1 - cos0) / 2; b1 = 1 - cos0; b2 = (1 - cos0) / 2
        a0 = 1 + alpha;      a1 = -2*cos0; a2 = 1 - alpha
    } else if (ftype == "high_pass" || ftype == "resonant_high_pass") {
        b0 = (1 + cos0) / 2; b1 = -(1 + cos0); b2 = (1 + cos0) / 2
        a0 = 1 + alpha;      a1 = -2*cos0;     a2 = 1 - alpha
    } else if (ftype == "band_pass") {
        b0 = alpha;    b1 = 0;       b2 = -alpha
        a0 = 1 + alpha; a1 = -2*cos0; a2 = 1 - alpha
    } else if (ftype == "band_stop") {
        b0 = 1;        b1 = -2*cos0; b2 = 1
        a0 = 1 + alpha; a1 = -2*cos0; a2 = 1 - alpha
    } else {
        return 0
    }
    omega = 2 * 3.141592653589793 * f / fs
    if (omega >= 3.141) omega = 3.141
    c1 = cos(omega);  s1 = -sin(omega)
    c2 = cos(2*omega); s2 = -sin(2*omega)
    nr = b0 + b1*c1 + b2*c2
    ni =      b1*s1 + b2*s2
    dr = a0 + a1*c1 + a2*c2
    di =      a1*s1 + a2*s2
    m2 = (nr*nr + ni*ni) / (dr*dr + di*di)
    if (m2 <= 1e-24) return -120
    return 10 * log(m2) / ln10()
}
BEGIN {
    section      = ""
    bands        = 0
    preamp_gain  = 0
    SR           = 48000
    hp_en = 0; hp_f = 20;    hp_r = 0
    lp_en = 0; lp_f = 20000; lp_r = 0
}
{ sub(/#.*$/, "") }
/^[ \t]*\[\[eq\.band\]\]/ {
    bands++
    section = "band"
    btype[bands] = "parametric"
    bfreq[bands] = 1000
    bgain[bands] = 0
    bbw[bands]   = 1.0
    next
}
/^[ \t]*\[device\]/              { section = "device"; next }
/^[ \t]*\[preamp\]/               { section = "preamp"; next }
/^[ \t]*\[effects\.high_pass\]/   { section = "hp";     next }
/^[ \t]*\[effects\.low_pass\]/    { section = "lp";     next }
/^[ \t]*\[/                       { section = "other";  next }
/=/ {
    eqpos = index($0, "=")
    if (eqpos == 0) next
    key = trim(substr($0, 1, eqpos - 1))
    val = trim(substr($0, eqpos + 1))
    val = strip_q(val)
    if      (section == "device" && key == "sample_rate")   SR = val + 0
    else if (section == "preamp" && key == "gain_db")       preamp_gain = val + 0
    else if (section == "hp") {
        if      (key == "enabled")          hp_en = (val == "true") ? 1 : 0
        else if (key == "cutoff_frequency") hp_f  = val + 0
        else if (key == "resonance")        hp_r  = val + 0
    } else if (section == "lp") {
        if      (key == "enabled")          lp_en = (val == "true") ? 1 : 0
        else if (key == "cutoff_frequency") lp_f  = val + 0
        else if (key == "resonance")        lp_r  = val + 0
    } else if (section == "band") {
        if      (key == "type")      btype[bands] = val
        else if (key == "frequency") bfreq[bands] = val + 0
        else if (key == "gain_db")   bgain[bands] = val + 0
        else if (key == "bandwidth") bbw[bands]   = val + 0
    }
    next
}
END {
    fs = (SR > 0) ? SR : 48000
    # Convert AUFilter resonance (dB) to an equivalent octave bandwidth:
    # Q = 10^(res/20); alpha = sin0*sinh((ln2/2)*bw*w0/sin0) = sin0/(2Q)
    # => bw ~ (2/ln2) * asinh(1/(2Q))
    hp_q  = exp(hp_r * ln10() / 20)
    lp_q  = exp(lp_r * ln10() / 20)
    hp_bw = (2.0 / log(2)) * asinh_fn(1.0 / (2.0 * hp_q))
    lp_bw = (2.0 / log(2)) * asinh_fn(1.0 / (2.0 * lp_q))
    if (hp_bw <= 0.05) hp_bw = 0.05
    if (lp_bw <= 0.05) lp_bw = 0.05
    # Layout
    W        = 1000
    ML       = 90; MR = 40; MT = 40
    plot_w   = W - ML - MR
    plot_h   = 420
    line_h   = 15
    p_start  = MT + plot_h + 45
    p_lines  = bands + 5
    H        = p_start + p_lines * line_h + 25
    # Log-frequency axis 20 Hz .. 20 kHz
    f_min  = 20.0; f_max = 20000.0
    lf_min = log10(f_min); lf_max = log10(f_max)
    # Sample composite response
    N = 600
    max_d = -1e9; min_d = 1e9
    for (i = 0; i <= N; i++) {
        t  = i / N
        lf = lf_min + (lf_max - lf_min) * t
        ff = exp(lf * ln10())
        freq[i] = ff
        total = preamp_gain
        for (b = 1; b <= bands; b++)
            total += mag_db(ff, fs, btype[b], bfreq[b], bgain[b], bbw[b])
        if (hp_en) total += mag_db(ff, fs, "high_pass", hp_f, 0, hp_bw)
        if (lp_en) total += mag_db(ff, fs, "low_pass",  lp_f, 0, lp_bw)
        sum_db[i] = total
        if (total > max_d) max_d = total
        if (total < min_d) min_d = total
    }
    # Y range rounded outward to nearest 6 dB, minimum +/-12 dB window
    db_top = max_d + 3
    db_bot = min_d - 3
    if (db_top < 12)  db_top =  12
    if (db_bot > -12) db_bot = -12
    db_top = 6 * int((db_top + 5.999) / 6)
    if (db_bot > 0) db_bot = 0
    db_bot = -6 * int((-db_bot + 5.999) / 6)
    print "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
    printf "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"0 0 %d %d\">\n", W, H, W, H
    print "<style>"
    print "  .bg{fill:#15161b;}"
    print "  .plotbg{fill:#1c1e26;}"
    print "  .grid{stroke:#2b2e3a;stroke-width:1;}"
    print "  .gridmin{stroke:#23252f;stroke-width:1;}"
    print "  .zero{stroke:#5a6078;stroke-width:1;stroke-dasharray:4,3;}"
    print "  .tick{fill:#9096a8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
    print "  .band{fill:none;stroke:#4a90e2;stroke-width:1;stroke-opacity:0.35;}"
    print "  .filt{fill:none;stroke:#7ed321;stroke-width:1;stroke-opacity:0.45;stroke-dasharray:5,3;}"
    print "  .total{fill:none;stroke:#f5a623;stroke-width:2.2;stroke-linejoin:round;}"
    print "  .title{fill:#e6e8ef;font-family:Menlo,Consolas,monospace;font-size:14px;font-weight:bold;}"
    print "  .subtitle{fill:#9096a8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
    print "  .param{fill:#c8ccd8;font-family:Menlo,Consolas,monospace;font-size:11px;}"
    print "  .plabel{fill:#f5a623;font-family:Menlo,Consolas,monospace;font-size:11px;font-weight:bold;}"
    print "  .axis{stroke:#4a4d5c;stroke-width:1;fill:none;}"
    print "</style>"
    printf "<rect class=\"bg\" width=\"%d\" height=\"%d\"/>\n", W, H
    printf "<rect class=\"plotbg\" x=\"%d\" y=\"%d\" width=\"%d\" height=\"%d\"/>\n", ML, MT, plot_w, plot_h
    printf "<text class=\"title\" x=\"%d\" y=\"%d\">audiofx EQ response  fs=%d Hz  %d bands</text>\n", ML, MT - 18, fs, bands
    printf "<text class=\"subtitle\" x=\"%d\" y=\"%d\">%s</text>\n", ML + plot_w, MT - 18, xml_esc(RENDERED)
    # Minor vertical gridlines (every integer multiple in each decade)
    for (dec = 1; dec <= 4; dec++) {
        base = 10 ^ dec
        for (mul = 2; mul <= 9; mul++) {
            ff = base * mul
            if (ff < f_min || ff > f_max) continue
            xx = ML + plot_w * (log10(ff) - lf_min) / (lf_max - lf_min)
            printf "<line class=\"gridmin\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\"/>\n", xx, MT, xx, MT + plot_h
        }
    }
    # Major vertical gridlines
    n_major = split("20 50 100 200 500 1000 2000 5000 10000 20000", vt, " ")
    split("20 50 100 200 500 1k 2k 5k 10k 20k",                       vl, " ")
    for (i = 1; i <= n_major; i++) {
        ff = vt[i] + 0
        xx = ML + plot_w * (log10(ff) - lf_min) / (lf_max - lf_min)
        printf "<line class=\"grid\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\"/>\n", xx, MT, xx, MT + plot_h
        printf "<text class=\"tick\" x=\"%.2f\" y=\"%d\" text-anchor=\"middle\">%s</text>\n", xx, MT + plot_h + 16, vl[i]
    }
    printf "<text class=\"tick\" x=\"%d\" y=\"%d\" text-anchor=\"middle\">Frequency (Hz)</text>\n", ML + plot_w/2, MT + plot_h + 34
    # Horizontal gridlines every 6 dB
    for (d = db_bot; d <= db_top; d += 6) {
        yy  = MT + plot_h * (db_top - d) / (db_top - db_bot)
        cls = (d == 0) ? "zero" : "grid"
        printf "<line class=\"%s\" x1=\"%d\" y1=\"%.2f\" x2=\"%d\" y2=\"%.2f\"/>\n", cls, ML, yy, ML + plot_w, yy
        printf "<text class=\"tick\" x=\"%d\" y=\"%.2f\" text-anchor=\"end\">%+d dB</text>\n", ML - 8, yy + 4, d
    }
    # Individual band curves
    for (b = 1; b <= bands; b++) {
        pts = ""
        for (i = 0; i <= N; i++) {
            xx = ML + plot_w * i / N
            dd = mag_db(freq[i], fs, btype[b], bfreq[b], bgain[b], bbw[b])
            yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
            if (yy < MT)           yy = MT
            if (yy > MT + plot_h)  yy = MT + plot_h
            pts = pts sprintf("%.2f,%.2f ", xx, yy)
        }
        printf "<polyline class=\"band\" points=\"%s\"/>\n", pts
    }
    # HP / LP individual curves
    if (hp_en) {
        pts = ""
        for (i = 0; i <= N; i++) {
            xx = ML + plot_w * i / N
            dd = mag_db(freq[i], fs, "high_pass", hp_f, 0, hp_bw)
            yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
            if (yy < MT)           yy = MT
            if (yy > MT + plot_h)  yy = MT + plot_h
            pts = pts sprintf("%.2f,%.2f ", xx, yy)
        }
        printf "<polyline class=\"filt\" points=\"%s\"/>\n", pts
    }
    if (lp_en) {
        pts = ""
        for (i = 0; i <= N; i++) {
            xx = ML + plot_w * i / N
            dd = mag_db(freq[i], fs, "low_pass", lp_f, 0, lp_bw)
            yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
            if (yy < MT)           yy = MT
            if (yy > MT + plot_h)  yy = MT + plot_h
            pts = pts sprintf("%.2f,%.2f ", xx, yy)
        }
        printf "<polyline class=\"filt\" points=\"%s\"/>\n", pts
    }
    # Composite curve
    pts = ""
    for (i = 0; i <= N; i++) {
        xx = ML + plot_w * i / N
        dd = sum_db[i]
        yy = MT + plot_h * (db_top - dd) / (db_top - db_bot)
        if (yy < MT)           yy = MT
        if (yy > MT + plot_h)  yy = MT + plot_h
        pts = pts sprintf("%.2f,%.2f ", xx, yy)
    }
    printf "<polyline class=\"total\" points=\"%s\"/>\n", pts
    # Band labels at each band centre frequency along the top of plot
    for (b = 1; b <= bands; b++) {
        if (bfreq[b] < f_min || bfreq[b] > f_max) continue
        xx = ML + plot_w * (log10(bfreq[b]) - lf_min) / (lf_max - lf_min)
        printf "<line class=\"gridmin\" x1=\"%.2f\" y1=\"%d\" x2=\"%.2f\" y2=\"%d\" stroke=\"#f5a623\" stroke-opacity=\"0.4\"/>\n", xx, MT, xx, MT + plot_h
        printf "<text class=\"plabel\" x=\"%.2f\" y=\"%d\" text-anchor=\"middle\">%d</text>\n", xx, MT - 4, b
    }
    # Plot border
    printf "<rect class=\"axis\" x=\"%d\" y=\"%d\" width=\"%d\" height=\"%d\"/>\n", ML, MT, plot_w, plot_h
    # Parameter block
    yy = p_start
    printf "<text class=\"param\" x=\"%d\" y=\"%d\">Preamp:     %+7.2f dB</text>\n", ML, yy, preamp_gain
    yy += line_h
    for (b = 1; b <= bands; b++) {
        printf "<text class=\"param\" x=\"%d\" y=\"%d\">Band %d:     %-22s f=%9.2f Hz   gain=%+7.2f dB   BW=%6.3f oct</text>\n", ML, yy, b, xml_esc(btype[b]), bfreq[b], bgain[b], bbw[b]
        yy += line_h
    }
    hp_s = hp_en ? "enabled " : "disabled"
    lp_s = lp_en ? "enabled " : "disabled"
    printf "<text class=\"param\" x=\"%d\" y=\"%d\">High-pass:  %s   cutoff=%9.2f Hz   resonance=%+6.2f dB</text>\n", ML, yy, hp_s, hp_f, hp_r
    yy += line_h
    printf "<text class=\"param\" x=\"%d\" y=\"%d\">Low-pass:   %s   cutoff=%9.2f Hz   resonance=%+6.2f dB</text>\n", ML, yy, lp_s, lp_f, lp_r
    yy += line_h
    printf "<text class=\"param\" x=\"%d\" y=\"%d\">Config:     %s</text>\n", ML, yy, xml_esc(CONFIG_PATH)
    yy += line_h
    printf "<text class=\"param\" x=\"%d\" y=\"%d\">Rendered:   %s</text>\n", ML, yy, xml_esc(RENDERED)
    print "</svg>"
}
