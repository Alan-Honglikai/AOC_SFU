import math
import os

# Configuration
DATA_WIDTH = 16
FRAC_WIDTH = 8
SCALE = 2 ** FRAC_WIDTH

def float_to_fixed(f):
    val = int(round(f * SCALE))
    # clamp to signed 16-bit
    min_val = -32768
    max_val = 32767
    if val < min_val:
        val = min_val
    elif val > max_val:
        val = max_val
    return val & 0xFFFF

def fixed_to_float(x):
    # sign extension for 16-bit
    if x & 0x8000:
        x_val = x - 65536
    else:
        x_val = x
    return x_val / SCALE

def to_signed_16(val):
    val = val & 0xFFFF
    return val if val < 32768 else val - 65536

def fp_mul(a, b):
    # exact simulation of hw fp_mul
    prod = a * b
    # arithmetic shift right by 8
    prod = prod >> 8
    if prod > 32767:
        return 32767
    elif prod < -32768:
        return -32768
    return prod

def q8_8_ceil(val):
    # val is signed 16-bit Q8.8 integer
    int_part = val >> 8
    frac_part = val & 0xFF
    if frac_part != 0:
        return to_signed_16((int_part + 1) << 8)
    else:
        return to_signed_16(int_part << 8)

# --- GELU Reference ---
def gelu_ref_float(x):
    # standard GELU
    return 0.5 * x * (1.0 + math.erf(x / math.sqrt(2.0)))

def gelu_npla_approx(x_float):
    # Piecewise linear approximation of GELU
    # Let's divide into intervals of width 0.5 from -4.0 to 4.0
    # For x < -4.0, y = 0
    # For x > 4.0, y = x
    # For intervals in between, we do linear interpolation
    if x_float <= -4.0:
        return 0.0
    elif x_float >= 4.0:
        return x_float
    
    # Non-uniform intervals or uniform intervals?
    # The guide says "非均勻區間邊界 (b_l ... b_r)"
    # Let's define non-uniform intervals for [-4, 4]
    # For gelu, the main non-linear part is between -3 and 2.
    # Outside that, it quickly approaches 0 (negative side) or x (positive side).
    # Let's define the boundaries:
    boundaries = [-4.0, -3.0, -2.0, -1.5, -1.0, -0.5, 0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0]
    
    # Find which interval x_float falls in
    idx = 0
    for i in range(len(boundaries) - 1):
        if boundaries[i] <= x_float <= boundaries[i+1]:
            idx = i
            break
    else:
        if x_float < boundaries[0]:
            return 0.0
        else:
            return x_float
            
    b_l = boundaries[idx]
    b_r = boundaries[idx+1]
    
    # Golden values at boundaries
    y_l = gelu_ref_float(b_l)
    y_r = gelu_ref_float(b_r)
    
    # Linear interpolation: y = y_l + (x - b_l) * (y_r - y_l) / (b_r - b_l)
    # y = (x - b_l) * k + r, where k = (y_r - y_l)/(b_r - b_l) and r = y_l
    k = (y_r - y_l) / (b_r - b_l)
    r = y_l
    return (x_float - b_l) * k + r

# --- Softmax Reference (Bit-Accurate HW Emulator) ---
LPW_LUT_K = [0x00c2, 0x00e6, 0x0112, 0x0146]
LPW_LUT_R = [0x0100, 0x0130, 0x016a, 0x01af]
PLF4_DIV_K = [
    0xE000, 0xF800, 0xFE00, 0xFF80, 0xFFE0, 0xFFF8, 0xFFFD, 0xFFFF
]
PLF4_DIV_R = [
    0x0800, 0x0400, 0x0200, 0x0100, 0x0080, 0x0040, 0x0020, 0x0015
]

def lpw_pow2_frac(F):
    seg = F >> 6
    frac_scaled = (F & 0x3F) << 2
    k = to_signed_16(LPW_LUT_K[seg])
    r = to_signed_16(LPW_LUT_R[seg])
    prod = fp_mul(frac_scaled, k)
    return to_signed_16(prod + r)

def pow2_approx(x):
    I = x >> 8
    F = x & 0xFF
    frac_val = lpw_pow2_frac(F)
    neg_I = -I
    shift_amt = 15 if neg_I > 15 else neg_I
    return to_signed_16(frac_val >> shift_amt)

def plf4_div(x):
    idx = 0
    for i in range(8):
        if x >= PLF4_BOUNDS[i+1]:
            idx += 1
    if idx >= 8:
        idx = 7
    b = PLF4_BOUNDS[idx]
    k = to_signed_16(PLF4_DIV_K[idx])
    r = to_signed_16(PLF4_DIV_R[idx])
    x_minus_b = to_signed_16(x - b)
    prod = fp_mul(x_minus_b, k)
    return to_signed_16(prod + r)

def softmax_softermax_approx(inputs_float):
    # inputs_float is a list of 8 floats
    # 1. Convert to Q8.8 signed integers
    vec_fixed = [to_signed_16(float_to_fixed(x)) for x in inputs_float]
    
    # 2. Process first slice of 4 elements (0 to 3)
    slice0 = vec_fixed[0:4]
    max0 = max(slice0)
    m0 = q8_8_ceil(max0)
    
    pow2_vals0 = []
    for x in slice0:
        pow2_vals0.append(pow2_approx(x - m0))
    sum0 = sum(pow2_vals0)
    
    # 3. Process second slice of 4 elements (4 to 7)
    slice1 = vec_fixed[4:8]
    max1 = max(slice1)
    m1 = q8_8_ceil(max1)
    
    m_new = m1 if m1 > m0 else m0
    diff_m = m_new - m0
    shift_diff = 15 if (diff_m >> 8) > 15 else (diff_m >> 8)
    
    if m_new > m0:
        scaled_pow2_vals0 = [to_signed_16(val >> shift_diff) for val in pow2_vals0]
        sum0_scaled = to_signed_16(sum0 >> shift_diff)
    else:
        scaled_pow2_vals0 = pow2_vals0
        sum0_scaled = sum0
        
    pow2_vals1 = []
    for x in slice1:
        pow2_vals1.append(pow2_approx(x - m_new))
    sum1 = sum(pow2_vals1)
    
    total_sum = to_signed_16(sum0_scaled + sum1)
    all_pow2_vals = scaled_pow2_vals0 + pow2_vals1
    
    # 4. Reciprocal via PLF4 div
    recip = plf4_div(total_sum)
    
    # 5. Output values
    outputs_float = []
    for val in all_pow2_vals:
        y_fixed = fp_mul(val, recip)
        outputs_float.append(fixed_to_float(y_fixed))
        
    return outputs_float


# --- LayerNorm Reference (Bit-Accurate HW Emulator) ---
# Constants from sfu_pkg.sv
PLF4_BOUNDS = [
    0x0020, 0x0040, 0x0080, 0x0100,
    0x0200, 0x0400, 0x0800, 0x0C00, 0x1000
]
PLF4_RSQRT_K = [
    0xF95F, 0xFDA8, 0xFF2C, 0xFFB5,
    0xFFE5, 0xFFF7, 0xFFFC, 0xFFFE
]
PLF4_RSQRT_R = [
    0x02D4, 0x0200, 0x016A, 0x0100,
    0x00B5, 0x0080, 0x005B, 0x004A
]


def plf4_rsqrt(x_q8):
    # clamp x_q8 to 16.0 (16'h1000)
    if x_q8 > 0x1000:
        x_q8 = 0x1000
        
    # find interval
    idx = 0
    for i in range(8):
        if x_q8 >= PLF4_BOUNDS[i+1]:
            idx += 1
    if idx >= 8:
        idx = 7
    
    b = PLF4_BOUNDS[idx]
    k = to_signed_16(PLF4_RSQRT_K[idx])
    r = PLF4_RSQRT_R[idx]
    
    x_minus_b = x_q8 - b
    prod = fp_mul(x_minus_b, k)
    return prod + r

def layernorm_ref_float(inputs_float, gamma=1.0, beta=0.0, eps=1e-5):
    # Two-stage parallel computation
    C = len(inputs_float)
    if C == 0:
        return []
    
    # Inputs to Q8.8
    in_x = [float_to_fixed(x) for x in inputs_float]
    in_x = [to_signed_16(x) for x in in_x]
    
    # x2 in full precision Q16.16 equivalent
    x2 = [x * x for x in in_x]
    
    slice_sum = sum(in_x)
    slice_sq_sum = sum(x2)
    
    # mean
    mean_val = slice_sum >> 3
    # mean_sq
    mean_sq = mean_val * mean_val
    
    # var_val_q16
    var_val_q16 = (slice_sq_sum >> 3) - mean_sq
    
    # back to Q8.8
    temp_var_q8 = var_val_q16 >> 8
    if var_val_q16 < 0:
        var_val = 0
    elif temp_var_q8 > 32767:
        var_val = 32767
    else:
        var_val = temp_var_q8
        
    plf4_req_x = var_val + 1 # add epsilon 16'h0001
    
    active_rsqrt = plf4_rsqrt(plf4_req_x)
    
    gamma_q8 = float_to_fixed(gamma)
    beta_q8 = float_to_fixed(beta)
    
    outputs_float = []
    for x in in_x:
        diff = x - mean_val
        norm_val = fp_mul(diff, active_rsqrt)
        scale_val = fp_mul(norm_val, gamma_q8)
        y = scale_val + beta_q8
        
        # clamp to 16-bit signed
        if y > 32767:
            y = 32767
        elif y < -32768:
            y = -32768
            
        outputs_float.append(fixed_to_float(y & 0xFFFF))
        
    return outputs_float

def main():
    os.makedirs("sim", exist_ok=True)
    
    # 1. GELU Test Data
    # Generate 512 test cases covering corner cases, special values, and boundary epsilon values
    gelu_inputs = [
        -128.0, 127.9961, 0.0, 1.0/256.0, -1.0/256.0, -100.0, 100.0, 5.0, -5.0, 6.0, -6.0, 4.5, -4.5
    ]
    # Boundaries and their epsilon neighbors
    boundaries = [-4.0, -3.0, -2.0, -1.5, -1.0, -0.5, 0.0, 0.5, 1.0, 1.5, 2.0, 3.0, 4.0]
    eps = 1.0 / 256.0
    for b in boundaries:
        gelu_inputs.extend([b, b - eps, b + eps])
        
    # Add a linear sweep from -10.0 to 10.0 to fill up to 512 elements
    current_count = len(gelu_inputs)
    needed = 512 - current_count
    for i in range(needed):
        val = -10.0 + (20.0 * i / float(needed - 1))
        gelu_inputs.append(val)
        
    with open("sim/gelu_in.hex", "w") as f_in, open("sim/gelu_out.hex", "w") as f_out:
        for x in gelu_inputs:
            x_fixed = float_to_fixed(x)
            y_approx = gelu_npla_approx(x)
            y_fixed = float_to_fixed(y_approx)
            f_in.write(f"{x_fixed:04x}\n")
            f_out.write(f"{y_fixed:04x}\n")
            
    # 2. Softmax Test Data
    # Vector length 8, generate 64 vectors (512 elements total)
    softmax_vectors = [
        # Normal vectors
        [0.1, 0.5, -0.3, 0.8, -1.2, 0.0, 1.4, -0.5],
        [-2.0, -3.0, -1.0, -4.0, -5.0, -2.5, -1.5, -3.5],
        [1.0, 1.2, 1.5, 0.8, 0.9, 1.1, 1.3, 1.4],
        [3.0, -3.0, 2.0, -2.0, 1.0, -1.0, 0.0, 0.5],
        
        # Corner cases
        [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0], # all zeros
        [-0.1, -0.2, -0.3, -0.4, -0.5, -0.6, -0.7, -0.8], # small negative
        [2.5, 2.5, 2.5, 2.5, 2.5, 2.5, 2.5, 2.5], # all same positive
        [-1.0, 2.0, -3.0, 4.0, -5.0, 5.0, -2.0, 1.0], # high variance
        [-100.0, -100.0, -100.0, -100.0, -100.0, -100.0, -100.0, -100.0], # very small (large negative)
        [10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0, 10.0], # large positive
        [-10.0, -5.0, 0.0, 5.0, 10.0, 15.0, -15.0, -20.0], # wide range
        [0.001, -0.001, 0.002, -0.002, 0.0, 0.0, -0.005, 0.005], # very small values near zero
        [1.99, 1.99, 1.99, 1.99, -1.99, -1.99, -1.99, -1.99], # near integers
        [2.0, 2.0, 2.0, 2.0, -2.0, -2.0, -2.0, -2.0], # integers
        [-4.5, -4.5, -4.5, -4.5, 4.5, 4.5, 4.5, 4.5], # half integers
        [127.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, -128.0], # extreme max/min
    ]
    
    # Fill up to 64 vectors with random-like distributions using sine/cosine for determinism
    current_vecs = len(softmax_vectors)
    needed_vecs = 64 - current_vecs
    for i in range(needed_vecs):
        vec = []
        for j in range(8):
            # Generate deterministic pseudo-random values
            val = math.sin((i * 8 + j) * 1.3) * 5.0 + math.cos(i * 2.7) * 2.0
            vec.append(val)
        softmax_vectors.append(vec)
    
    with open("sim/softmax_in.hex", "w") as f_in, open("sim/softmax_out.hex", "w") as f_out:
        for vec in softmax_vectors:
            outputs = softmax_softermax_approx(vec)
            for x, y in zip(vec, outputs):
                f_in.write(f"{float_to_fixed(x):04x}\n")
                f_out.write(f"{float_to_fixed(y):04x}\n")

    # 3. LayerNorm Test Data
    # Vector length 8, generate 64 vectors (512 elements total)
    # gamma = 1.0 (fixed point hex 0100), beta = 0.0 (hex 0000)
    layernorm_vectors = softmax_vectors # reuse same inputs for variety
    
    with open("sim/layernorm_in.hex", "w") as f_in, open("sim/layernorm_out.hex", "w") as f_out:
        for vec in layernorm_vectors:
            outputs = layernorm_ref_float(vec, gamma=1.0, beta=0.0)
            for x, y in zip(vec, outputs):
                f_in.write(f"{float_to_fixed(x):04x}\n")
                f_out.write(f"{float_to_fixed(y):04x}\n")
                
    print("Test data generation complete. Hex files written to sim/")

if __name__ == "__main__":
    main()
