local SG = require(game:GetService("ReplicatedStorage").SceneGeneration.SG)
local Attributes = {ShelfCount=5, BookDensity=12}
return {
	Attributes = Attributes,
	Schema = { ShelfCount = { shape = false }, BookDensity = { shape = false } },
	OnGenerate = function(parameters, container)
		SG.into(container, function()
			        local A=SG.attributes({ShelfCount=5, BookDensity=12})
			        local s=SG.size(Vector3.new(6,10,2.4))
			        local w,h,d=s.X,s.Y,s.Z
			        SG.boxes({
			            0.32,h,d, -w/2+0.16,h/2,0,"wood",
			            0.32,h,d, w/2-0.16,h/2,0,"wood",
			            w,h,0.2, 0,h/2,d/2-0.1,"edge",
			            w+0.3,0.4,d+0.2, 0,h-0.2,0,"oak",
			            w+0.15,0.35,d+0.1, 0,0.175,0,"oak"
			        })
			        local count=math.max(3,math.floor(A.ShelfCount))
			        local step=(h-0.8)/count
			        local colors={"red","sage","blue","violet","wood"}
			        for level=0,count-1 do
			            local y=0.35+level*step
			            SG.box(w-0.3,0.16,d,SG.pos(0,y,0),"oak")
			            local n=math.max(5,math.floor(A.BookDensity*w/6))
			            local pitch=(w-0.9)/n
			            for j=1,n do
			                local bh=step*(0.58+0.17*((j*3+level)%5)/4)
			                local bw=pitch*0.83
			                local x=-w/2+0.45+(j-0.5)*pitch
			                local z=-0.22+0.07*((j+level)%3)
			                SG.box(bw,bh,d*0.62,SG.pos(x,y+0.08+bh/2,z),colors[(j+level*2)%5+1])
			                for _,v in ipairs({0.22,0.79}) do
			                    SG.box(bw*0.9,0.045,0.035,SG.pos(x,y+0.08+bh*v,z-d*0.31-0.02),"gold")
			                end
			            end
			        end
			        SG.box(0.18,h-0.6,0.12,SG.pos(-w/2+0.38,h/2,-d/2-0.02),"gold")
			        SG.box(0.18,h-0.6,0.12,SG.pos(w/2-0.38,h/2,-d/2-0.02),"gold")

		end, parameters.Attributes, parameters.Size)
	end,
}
